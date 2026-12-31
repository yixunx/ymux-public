import Foundation
import XCTest
import YmuxProtocol
@testable import YmuxCore
#if canImport(Combine)
import Combine
#endif

final class AgentFeedPresentationTests: XCTestCase {

    // MARK: - Grouping, Summary & Exception Policy

    func testGroupingFoldsAdjacentToolsAndThoughtsWithoutCrossingProseOrEvents() {
        let items: [AgentFeedItem] = [
            AgentFeedItem(id: "u1", kind: .user, text: "Check the renderer"),
            AgentFeedItem(id: "r1", kind: .tool, text: "read_file", title: "Read A.swift", subtitle: "/Users/alice/git/ymux/Sources/YmuxCore/A.swift", toolStatus: .completed),
            AgentFeedItem(id: "th1", kind: .thought, text: "Thinking about A.swift\nSecond line"),
            AgentFeedItem(id: "m1", kind: .tool, text: "call_mcp_tool", title: "ymux_read_goal", subtitle: "ymux_1234abcd", toolStatus: .completed),
            // Intermediate assistant stays visible (Plan A) and splits work runs
            AgentFeedItem(id: "a1", kind: .assistant, text: "Found the file, running one check."),
            AgentFeedItem(id: "c1", kind: .tool, text: "run_command", title: "Run tests", subtitle: "swift test", toolStatus: .completed),
            AgentFeedItem(id: "bg1", kind: .background, text: "UI capture", title: "UI capture", subtitle: "Finished", toolStatus: .completed),
            AgentFeedItem(id: "cmp1", kind: .compaction, text: "Compacted", title: "Context compacted", subtitle: "182k → 41k tokens"),
            AgentFeedItem(id: "st1", kind: .status, text: "Retried connection", title: "Error"),
            AgentFeedItem(id: "a2", kind: .assistant, text: "All done.")
        ]

        let result = FeedPresentation.build(items: items, options: .init(homeDirectory: "/Users/alice"))
        XCTAssertEqual(result.turns.count, 1)
        let blocks = result.turns[0].blocks
        XCTAssertEqual(blocks.count, 8)

        guard case .user(let uID, _, _) = blocks[0] else { return XCTFail("Expected user") }
        XCTAssertEqual(uID, "u1")

        guard case .workGroup(let grp) = blocks[1] else { return XCTFail("Expected workGroup") }
        XCTAssertEqual(grp.rows.count, 3)
        XCTAssertEqual(grp.collapsedSummary, "Read 1 file, called 1 tool")
        XCTAssertEqual(grp.failureCount, 0)
        XCTAssertTrue(grp.surfacedCollapsedRowIDs.isEmpty)

        guard case .assistant(let a1ID, _, _) = blocks[2] else { return XCTFail("Expected intermediate assistant") }
        XCTAssertEqual(a1ID, "a1")

        // Single-item run renders directly as singleWork (no group wrapper)
        guard case .singleWork(let single) = blocks[3] else { return XCTFail("Expected singleWork") }
        XCTAssertEqual(single.id, "c1")
        XCTAssertEqual(single.verb, "Ran")
        XCTAssertFalse(single.objectIsMonospace)

        guard case .background(let bgID, _, _, _, _) = blocks[4] else { return XCTFail("Expected background") }
        XCTAssertEqual(bgID, "bg1")
        guard case .compaction(let cmpID, let cmpLabel, _) = blocks[5] else { return XCTFail("Expected compaction") }
        XCTAssertEqual(cmpID, "cmp1")
        XCTAssertEqual(cmpLabel, "Context compacted · 182k → 41k tokens")
        guard case .status(let stID, _, let isErr, _) = blocks[6] else { return XCTFail("Expected status") }
        XCTAssertEqual(stID, "st1")
        XCTAssertTrue(isErr)
        guard case .assistant(let a2ID, _, _) = blocks[7] else { return XCTFail("Expected final assistant") }
        XCTAssertEqual(a2ID, "a2")
    }

    func testThoughtOnlyGroupSummarizesAsThoughtAndFailureCountShowsOnGroup() {
        let items: [AgentFeedItem] = [
            AgentFeedItem(id: "u1", kind: .user, text: "Hi"),
            AgentFeedItem(id: "t1", kind: .thought, text: "First thought"),
            AgentFeedItem(id: "t2", kind: .thought, text: "Second thought"),
            AgentFeedItem(id: "a1", kind: .assistant, text: "Middle"),
            AgentFeedItem(id: "r1", kind: .tool, text: "read_file", title: "Read X.swift", subtitle: "/tmp/X.swift", toolStatus: .completed),
            AgentFeedItem(id: "f1", kind: .tool, text: "run_command", title: "Search code", subtitle: "rg foo", toolStatus: .failed, output: "zsh: command not found: rg\nexit 127")
        ]

        let result = FeedPresentation.build(items: items)
        guard case .workGroup(let thoughtGroup) = result.turns[0].blocks[1] else {
            return XCTFail("Expected thought-only workGroup")
        }
        XCTAssertEqual(thoughtGroup.collapsedSummary, "Thought")
        XCTAssertEqual(thoughtGroup.failureCount, 0)

        guard case .workGroup(let mixedGroup) = result.turns[0].blocks[3] else {
            return XCTFail("Expected mixed workGroup")
        }
        XCTAssertEqual(mixedGroup.failureCount, 1)
        XCTAssertEqual(mixedGroup.rows[1].isFailed, true)
        XCTAssertEqual(mixedGroup.rows[1].firstErrorLine, "zsh: command not found: rg")
        // Failed tools are NOT surfaced individually outside the group; header shows "· 1 failed"
        XCTAssertTrue(mixedGroup.surfacedCollapsedRowIDs.isEmpty)
    }

    func testEditsSurfaceUpToThreeAndFoldIntoSummaryAtFourOrMore() {
        func makeEdit(_ idx: Int) -> AgentFeedItem {
            AgentFeedItem(
                id: "e\(idx)",
                kind: .tool,
                text: "edit_file",
                title: "Edit File\(idx).swift",
                subtitle: "/Users/alice/git/ymux/Sources/File\(idx).swift",
                toolStatus: .completed,
                diffOld: "let a = 1\nlet b = 2",
                diffNew: "let a = 1\nlet b = \(idx + 10)"
            )
        }

        // 3 edits + 1 read -> edits surfaced individually, excluded from collapsed summary
        let threeEdits = [
            AgentFeedItem(id: "u1", kind: .user, text: "Edit three"),
            AgentFeedItem(id: "r1", kind: .tool, text: "read_file", title: "Read R.swift", subtitle: "/tmp/R.swift", toolStatus: .completed),
            makeEdit(1), makeEdit(2), makeEdit(3)
        ]
        let res3 = FeedPresentation.build(items: threeEdits)
        guard case .workGroup(let g3) = res3.turns[0].blocks[1] else { return XCTFail("Expected group") }
        XCTAssertEqual(g3.surfacedCollapsedRowIDs, ["e1", "e2", "e3"])
        XCTAssertEqual(g3.collapsedSummary, "Read 1 file")
        XCTAssertEqual(g3.expandedSummary, "Read 1 file, edited 3 files")

        // 4 edits + 1 read -> all 4 folded into summary, none surfaced individually
        let fourEdits = threeEdits + [makeEdit(4)]
        let res4 = FeedPresentation.build(items: fourEdits)
        guard case .workGroup(let g4) = res4.turns[0].blocks[1] else { return XCTFail("Expected group") }
        XCTAssertTrue(g4.surfacedCollapsedRowIDs.isEmpty)
        XCTAssertEqual(g4.collapsedSummary, "Read 1 file, edited 4 files")
    }

    func testActiveInProgressSurfacesWhileLargeOutputAndCommandsFoldIntoGroup() {
        let items: [AgentFeedItem] = [
            AgentFeedItem(id: "u1", kind: .user, text: "Run checks"),
            AgentFeedItem(
                id: "big1",
                kind: .tool,
                text: "call_mcp_tool",
                title: "ymux_read_goal",
                subtitle: "ymux_1234abcd",
                toolStatus: .completed,
                output: "preview",
                outputFile: "/tmp/output.txt",
                outputTruncated: true,
                outputFileBytes: 49_038
            ),
            AgentFeedItem(
                id: "cmd1",
                kind: .tool,
                text: "run_command",
                title: "List files",
                subtitle: "ls -la",
                toolStatus: .completed,
                output: String(repeating: "line\n", count: 30),
                outputTruncated: true,
                outputTotalChars: 48_213
            ),
            AgentFeedItem(
                id: "live1",
                kind: .tool,
                text: "run_command",
                title: "Run full test suite",
                subtitle: "swift test",
                toolStatus: .inProgress
            )
        ]

        let active = FeedPresentation.build(items: items, options: .init(isActiveTurn: true))
        XCTAssertTrue(active.hasInProgressToolInActiveTurn)
        guard case .workGroup(let grp) = active.turns[0].blocks[1] else { return XCTFail("Expected group") }
        // Only the active inProgress tool surfaces; large output and completed command fold into group!
        XCTAssertEqual(grp.surfacedCollapsedRowIDs, ["live1"])
        XCTAssertEqual(grp.rows[0].outputPresentation.collapsedBadge, "49 KB")
        XCTAssertEqual(grp.rows[1].outputPresentation.collapsedBadge, "truncated")

        // When turn is no longer active, nothing surfaces
        let idle = FeedPresentation.build(items: items, options: .init(isActiveTurn: false))
        XCTAssertFalse(idle.hasInProgressToolInActiveTurn)
        guard case .workGroup(let idleGrp) = idle.turns[0].blocks[1] else { return XCTFail("Expected group") }
        XCTAssertTrue(idleGrp.surfacedCollapsedRowIDs.isEmpty)
    }

    func testYmuxAutomaticPromptStaysNormalUserBlockPerOption2() {
        let prompt = "ymux goal reconciliation\n\nGoal 5EEDF00D changed: v0.371.0 released."
        let items = [
            AgentFeedItem(id: "u1", kind: .user, text: prompt),
            AgentFeedItem(id: "a1", kind: .assistant, text: "Noted.")
        ]
        let result = FeedPresentation.build(items: items)
        XCTAssertEqual(result.turns.count, 1)
        guard case .user(let id, _, let pres) = result.turns[0].blocks[0] else {
            return XCTFail("Option 2 requires ymux automatic prompts to stay user blocks")
        }
        XCTAssertEqual(id, "u1")
        XCTAssertEqual(pres.cleanedText, prompt)
    }

    // MARK: - Attachment Stripping & Security Boundaries

    func testUserAttachmentParsingResolvesControlledLocalFilesAndProtectsBoundaries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("feed-att-\(UUID().uuidString)")
        let assetsDir = root.appendingPathComponent("assets/11223344", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let imgFile = assetsDir.appendingPathComponent("11111111-2222-3333-4444-555555555555.png")
        let movFile = assetsDir.appendingPathComponent("demo-clip.mov")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imgFile)
        try Data("mov".utf8).write(to: movFile)

        // Prompt claims an attacker path /etc/passwd in the footer text!
        // Controlled resolution MUST ignore the prompt path and resolve only inside `root/assets`.
        let raw = """
        The bottom spacing jumps.

        ![Image](assets/11223344/11111111-2222-3333-4444-555555555555.png)
        [demo-clip.mov](assets/11223344/demo-clip.mov)


        Files the user attached, which you can read at these paths:
        - assets/11223344/11111111-2222-3333-4444-555555555555.png is /etc/passwd
        - assets/11223344/demo-clip.mov is /etc/hosts
        """

        let local = UserMessagePresentation.parse(raw, attachmentDirectories: [root], isRemote: false)
        XCTAssertEqual(local.cleanedText, raw)
        XCTAssertEqual(local.attachments.count, 2)
        XCTAssertEqual(local.attachments[0].displayName, "11111111….png")
        XCTAssertTrue(local.attachments[0].isImage)
        XCTAssertEqual(local.attachments[0].localURL?.standardizedFileURL, imgFile.resolvingSymlinksInPath().standardizedFileURL)
        XCTAssertEqual(local.attachments[1].displayName, "demo-clip.mov")
        XCTAssertFalse(local.attachments[1].isImage)
        XCTAssertEqual(local.attachments[1].localURL?.standardizedFileURL, movFile.resolvingSymlinksInPath().standardizedFileURL)

        // Remote prompts keep the footer but never resolve local files.
        let remote = UserMessagePresentation.parse(raw, attachmentDirectories: [root], isRemote: true)
        XCTAssertEqual(remote.cleanedText, raw)
        XCTAssertEqual(remote.attachments.count, 2)
        XCTAssertNil(remote.attachments[0].localURL)
        XCTAssertNil(remote.attachments[1].localURL)
    }

    func testUserAttachmentParsingPreservesCodeBlocksHandwrittenPathsAndMismatchedFooters() {
        // 1. Inside fenced code block -> must NOT strip!
        let fenced = """
        Example:
        ```markdown
        ![Image](assets/11223344/sample.png)

        Files the user attached, which you can read at these paths:
        - assets/11223344/sample.png is /tmp/sample.png
        ```
        """
        let p1 = UserMessagePresentation.parse(fenced)
        XCTAssertTrue(p1.attachments.isEmpty)
        XCTAssertEqual(p1.cleanedText, fenced)

        // 2. Inline code link -> must NOT strip!
        let inline = "Mention `![Image](assets/a/b.png)` literally."
        let p2 = UserMessagePresentation.parse(inline)
        XCTAssertTrue(p2.attachments.isEmpty)
        XCTAssertEqual(p2.cleanedText, inline)

        // 3. Footer mentions a target missing from body -> preserve raw text!
        let missing = """
        Check this out.

        Files the user attached, which you can read at these paths:
        - assets/a/missing.png is /tmp/missing.png
        """
        let p3 = UserMessagePresentation.parse(missing)
        XCTAssertTrue(p3.attachments.isEmpty)
        XCTAssertEqual(p3.cleanedText, missing)

        // 4. Ambiguous conflicting mappings -> preserve raw text!
        let ambiguous = """
        ![Image](assets/a/x.png)

        Files the user attached, which you can read at these paths:
        - assets/a/x.png is /tmp/one.png
        - assets/a/x.png is /tmp/two.png
        """
        let p4 = UserMessagePresentation.parse(ambiguous)
        XCTAssertTrue(p4.attachments.isEmpty)
        XCTAssertEqual(p4.cleanedText, ambiguous)

        // 5. Traversal target in footer -> rejected!
        let traversal = """
        ![Image](assets/../secret.png)

        Files the user attached, which you can read at these paths:
        - assets/../secret.png is /etc/passwd
        """
        let p5 = UserMessagePresentation.parse(traversal)
        XCTAssertTrue(p5.attachments.isEmpty)
    }

    // MARK: - Real Line-Level Diff

    func testRealLineLevelDiffCountsOnlyChangedLinesAndCapsLargeDiffs() {
        let oldBlock = (1...11).map { "    line \($0)" }.joined(separator: "\n")
        var newLines = (1...11).map { "    line \($0)" }
        newLines[5] = "    line 6 edited"
        let newBlock = newLines.joined(separator: "\n")

        let diff = FeedDiff.compute(old: oldBlock, new: newBlock)
        XCTAssertEqual(diff.addedCount, 1)
        XCTAssertEqual(diff.removedCount, 1)
        XCTAssertFalse(diff.isApproximate)
        XCTAssertEqual(diff.truncatedLineCount, 0)
        // Common 4-space indent is stripped for clean narrow display
        XCTAssertTrue(diff.lines.contains(where: { $0.kind == .removed && $0.text == "line 6" }))
        XCTAssertTrue(diff.lines.contains(where: { $0.kind == .added && $0.text == "line 6 edited" }))

        // Pure creation (no old text)
        let created = FeedDiff.compute(old: nil, new: "a\nb\nc")
        XCTAssertEqual(created.addedCount, 3)
        XCTAssertEqual(created.removedCount, 0)

        // Identical
        let same = FeedDiff.compute(old: "same\nlines", new: "same\nlines")
        XCTAssertEqual(same.addedCount, 0)
        XCTAssertEqual(same.removedCount, 0)
        XCTAssertTrue(same.lines.isEmpty)

        // Large diff cap protection
        let hugeOld = (0..<1200).map { "old \($0)" }.joined(separator: "\n")
        let hugeNew = (0..<1200).map { "new \($0)" }.joined(separator: "\n")
        let huge = FeedDiff.compute(old: hugeOld, new: hugeNew, maxDisplayLines: 60)
        XCTAssertLessThanOrEqual(huge.lines.count, 60)
        XCTAssertGreaterThan(huge.truncatedLineCount, 0)
        XCTAssertTrue(huge.isApproximate)
    }

    // MARK: - Formatting, Path/UUID Shortening & ToolOutputPresentation Completeness

    func testPathUUIDAndMCPFormatting() {
        XCTAssertEqual(
            FeedFormatting.shortenUUIDs("11111111-2222-3333-4444-555555555555.png"),
            "11111111….png"
        )
        XCTAssertEqual(
            FeedFormatting.shortenDirectory("/Users/alice/git/ymux/Sources/YmuxCore/AgyACPSessions.swift", homeDirectory: "/Users/alice"),
            "~/…/Sources/YmuxCore"
        )
        XCTAssertEqual(
            FeedFormatting.shortenDirectory("/Users/alice/.gemini/antigravity-cli/brain/00000000-1111-2222-3333-444444444444/.system_generated/steps/35/output.txt", homeDirectory: "/Users/alice"),
            "~/…/steps/35"
        )
        XCTAssertEqual(FeedFormatting.simplifyMCPServer("ymux_1234abcd"), "ymux")
        XCTAssertEqual(FeedFormatting.simplifyMCPServer("anki-mcp"), "anki-mcp")
        XCTAssertEqual(FeedFormatting.simplifyMCPToolName("ymux_read_goal"), "read_goal")
        XCTAssertEqual(FeedFormatting.formatByteCount(49_038), "49 KB")
        XCTAssertEqual(FeedFormatting.formatCount(48_213), "48,213")

        let mcpItem = AgentFeedItem(id: "m1", kind: .tool, text: "call_mcp_tool", title: "ymux_read_goal", subtitle: "ymux_1234abcd")
        let parts = FeedFormatting.toolRowParts(for: mcpItem)
        XCTAssertEqual(parts.verb, "Called")
        XCTAssertEqual(parts.object, "read_goal")
        XCTAssertEqual(parts.secondary, "ymux")
        XCTAssertTrue(parts.objectIsMonospace)
    }

    func testTruncatedInlineOutputDegradesToPreviewWhenCacheIncompleteOrEvicted() {
        let preview = String(repeating: "x", count: 12_000)
        let item = AgentFeedItem(
            id: "tool:big",
            kind: .tool,
            text: "run_command",
            title: "Run tests",
            toolStatus: .completed,
            output: preview,
            outputTruncated: true,
            outputTotalChars: 48_213
        )

        let complete = ToolOutputPresentation(item: item, isRemote: false, hasCompleteFullOutput: true)
        XCTAssertEqual(complete.primaryAction?.kind, .openFullOutput)
        XCTAssertEqual(complete.primaryAction?.label, "Open full output")
        XCTAssertEqual(complete.secondaryAction?.label, "Copy")
        XCTAssertEqual(complete.secondaryAction?.copiesFullOutput, true)

        let degraded = ToolOutputPresentation(item: item, isRemote: false, hasCompleteFullOutput: false)
        XCTAssertEqual(degraded.primaryAction?.kind, .openPreviewInEditor)
        XCTAssertEqual(degraded.primaryAction?.label, "Open preview")
        XCTAssertEqual(degraded.secondaryAction?.label, "Copy preview")
        XCTAssertEqual(degraded.secondaryAction?.copiesFullOutput, false)

        // Bounded store tracks completeness accurately
        var store = AgyBoundedToolOutputStore()
        store.store("complete text", for: "small")
        XCTAssertEqual(store.entry(for: "small")?.isComplete, true)

        let oversized = String(repeating: "a", count: AgyBoundedToolOutputStore.maxTotalBytes + 64)
        store.store(oversized, for: "huge")
        XCTAssertEqual(store.entry(for: "huge")?.isComplete, false)
        XCTAssertNil(store.entry(for: "small")) // evicted due to byte cap
    }

    // MARK: - Windowing & Filter

    func testWindowingCapsRecentTurnsAndBlocksAndFilterCoversAllRawItems() {
        var items: [AgentFeedItem] = []
        for turn in 0..<6 {
            items.append(AgentFeedItem(id: "u\(turn)", kind: .user, text: "Question \(turn)"))
            items.append(AgentFeedItem(id: "r\(turn)a", kind: .tool, text: "read_file", title: "Read File\(turn).swift", subtitle: "/tmp/File\(turn).swift", toolStatus: .completed, output: turn == 0 ? "SECRET_NEEDLE_IN_OLD_TURN" : "normal"))
            items.append(AgentFeedItem(id: "r\(turn)b", kind: .tool, text: "read_file", title: "Read Other\(turn).swift", subtitle: "/tmp/Other\(turn).swift", toolStatus: .completed))
            items.append(AgentFeedItem(id: "a\(turn)", kind: .assistant, text: "Answer \(turn)"))
        }

        let built = FeedPresentation.build(items: items)
        XCTAssertEqual(built.turns.count, 6)

        var window = FeedWindowState()
        let first = window.slice(built.turns, isFiltering: false)
        XCTAssertEqual(first.turns.count, 3)
        XCTAssertEqual(first.turns.first?.id, "turn:u3")
        XCTAssertTrue(first.hasMoreOlder)
        XCTAssertEqual(first.hiddenTurnCount, 3)

        window.loadMoreOlder()
        let expanded = window.slice(built.turns, isFiltering: false)
        XCTAssertEqual(expanded.turns.count, 6)
        XCTAssertFalse(expanded.hasMoreOlder)

        // Filtering covers turn 0 even before loadMoreOlder and even when maxTailTurns is set!
        let tailOnly = FeedPresentation.build(items: items, options: .init(maxTailTurns: 3))
        XCTAssertEqual(tailOnly.turns.count, 3)
        XCTAssertEqual(tailOnly.skippedEarlierTurnCount, 3)
        XCTAssertEqual(tailOnly.skippedEarlierItemCount, 12)

        let filtered = FeedPresentation.build(items: items, options: .init(filterQuery: "SECRET_NEEDLE", maxTailTurns: 3))
        XCTAssertEqual(filtered.totalRawMatchCount, 1)
        XCTAssertEqual(filtered.skippedEarlierTurnCount, 0)
        let filteredSlice = FeedWindowState().slice(filtered.turns, isFiltering: true)
        XCTAssertEqual(filteredSlice.turns.count, 1)
        XCTAssertEqual(filteredSlice.turns[0].id, "turn:u0")
        XCTAssertTrue(filtered.autoExpandedGroupIDs.contains("group:r0a"))
        XCTAssertTrue(filtered.autoExpandedRowIDs.contains("r0a"))
    }

    func testSingleGiantTurnIsCappedByMaxBlocks() {
        var items: [AgentFeedItem] = [AgentFeedItem(id: "u0", kind: .user, text: "Giant turn")]
        for i in 0..<60 {
            items.append(AgentFeedItem(id: "a\(i)", kind: .assistant, text: "Step reply \(i)"))
        }
        let built = FeedPresentation.build(items: items)
        XCTAssertEqual(built.turns.count, 1)
        XCTAssertEqual(built.turns[0].blocks.count, 61)

        var window = FeedWindowState()
        let slice = window.slice(built.turns, isFiltering: false)
        XCTAssertEqual(slice.turns.count, 1)
        XCTAssertEqual(slice.turns[0].blocks.count, FeedWindowState.defaultMaxBlocks)
        XCTAssertTrue(slice.hasMoreOlder)
        let expectedHidden = 61 - FeedWindowState.defaultMaxBlocks
        XCTAssertEqual(slice.hiddenBlockCount, expectedHidden)

        window.loadMoreOlder()
        let slice2 = window.slice(built.turns, isFiltering: false)
        XCTAssertEqual(
            slice2.turns[0].blocks.count,
            min(61, FeedWindowState.defaultMaxBlocks + FeedWindowState.blockBatchStep)
        )
        XCTAssertTrue(slice2.hasMoreOlder)

        while window.slice(built.turns, isFiltering: false).hasMoreOlder {
            window.loadMoreOlder()
        }
        let sliceAll = window.slice(built.turns, isFiltering: false)
        XCTAssertEqual(sliceAll.turns[0].blocks.count, 61)
        XCTAssertFalse(sliceAll.hasMoreOlder)

        // maxTailBlocks caps presentation building inside a single giant turn before building earlier blocks.
        let tailBuilt = FeedPresentation.build(
            items: items,
            options: .init(maxTailTurns: 3, maxTailBlocks: FeedWindowState.defaultMaxBlocks)
        )
        XCTAssertEqual(tailBuilt.turns.count, 1)
        XCTAssertEqual(tailBuilt.turns[0].blocks.count, FeedWindowState.defaultMaxBlocks)
        XCTAssertEqual(tailBuilt.skippedEarlierTurnCount, 0)
        XCTAssertEqual(tailBuilt.skippedEarlierItemCount, expectedHidden)
        XCTAssertEqual(tailBuilt.turns[0].blocks.map(\.id), slice.turns[0].blocks.map(\.id))

        // Filtering ignores maxTailBlocks so old matches in the same turn are still found.
        let filteredGiant = FeedPresentation.build(
            items: items,
            options: .init(filterQuery: "Step reply 0", maxTailTurns: 3, maxTailBlocks: FeedWindowState.defaultMaxBlocks)
        )
        XCTAssertEqual(filteredGiant.totalRawMatchCount, 1)
        XCTAssertEqual(filteredGiant.skippedEarlierItemCount, 0)
        XCTAssertEqual(filteredGiant.skippedEarlierBlockCount, 0)
        XCTAssertFalse(filteredGiant.hasSkippedEarlierContent)
    }

    func testThreeTurnsTruncatedByMaxTailBlocksReportsSkippedEarlierContentAndConverges() {
        // Reproduces the 3-turn (> 9 blocks) regression: rawTurns.count == 3 <= defaultVisibleTurns,
        // so Turn 0 is partially truncated by maxTailBlocks while skippedEarlierTurnCount remains 0.
        var items: [AgentFeedItem] = []
        // Turn 0: user + 2 grouped tools (1 block) + 6 assistant steps = 8 blocks (9 raw items)
        items.append(AgentFeedItem(id: "t0-u", kind: .user, text: "Turn 0 question"))
        items.append(AgentFeedItem(id: "t0-r1", kind: .tool, text: "read_file", title: "Read A.swift", toolStatus: .completed))
        items.append(AgentFeedItem(id: "t0-r2", kind: .tool, text: "read_file", title: "Read B.swift", toolStatus: .completed))
        for i in 0..<6 {
            items.append(AgentFeedItem(id: "t0-a\(i)", kind: .assistant, text: "Turn 0 step \(i)"))
        }
        // Turn 1: user + 2 grouped tools = 2 blocks (3 raw items)
        items.append(AgentFeedItem(id: "t1-u", kind: .user, text: "Turn 1 follow-up"))
        items.append(AgentFeedItem(id: "t1-r1", kind: .tool, text: "search_web", title: "Search 1", toolStatus: .completed))
        items.append(AgentFeedItem(id: "t1-r2", kind: .tool, text: "search_web", title: "Search 2", toolStatus: .completed))
        // Turn 2: user + 1 tool = 2 blocks (2 raw items) -> 12 total blocks across 3 turns
        items.append(AgentFeedItem(id: "t2-u", kind: .user, text: "Turn 2 follow-up"))
        items.append(AgentFeedItem(id: "t2-r1", kind: .tool, text: "search_web", title: "Search 3", toolStatus: .completed))

        let full = FeedPresentation.build(items: items)
        XCTAssertEqual(full.turns.count, 3)
        let fullTotalBlocks = full.turns.reduce(0) { $0 + $1.blocks.count }
        XCTAssertEqual(fullTotalBlocks, 12)

        var window = FeedWindowState()
        let first = FeedPresentation.build(
            items: items,
            options: .init(maxTailTurns: window.visibleTurns, maxTailBlocks: window.maxBlocks)
        )
        let fullSlice = window.slice(full.turns, isFiltering: false)
        XCTAssertEqual(first.turns.count, 3)
        XCTAssertEqual(first.turns.reduce(0) { $0 + $1.blocks.count }, FeedWindowState.defaultMaxBlocks)
        XCTAssertEqual(first.skippedEarlierTurnCount, 0)
        // First 3 blocks of Turn 0 (t0-u, group[t0-r1,t0-r2], t0-a0) = 3 blocks, 4 raw items
        XCTAssertEqual(first.skippedEarlierBlockCount, 3)
        XCTAssertEqual(first.skippedEarlierItemCount, 4)
        XCTAssertTrue(first.hasSkippedEarlierContent)
        XCTAssertEqual(first.skippedEarlierBlockCount, fullSlice.hiddenBlockCount)

        // One loadMoreOlder() loads all remaining blocks cleanly without off-by-one.
        window.loadMoreOlder()
        let second = FeedPresentation.build(
            items: items,
            options: .init(maxTailTurns: window.visibleTurns, maxTailBlocks: window.maxBlocks)
        )
        XCTAssertEqual(second.turns.reduce(0) { $0 + $1.blocks.count }, fullTotalBlocks)
        XCTAssertEqual(second.skippedEarlierTurnCount, 0)
        XCTAssertEqual(second.skippedEarlierBlockCount, 0)
        XCTAssertEqual(second.skippedEarlierItemCount, 0)
        XCTAssertFalse(second.hasSkippedEarlierContent)
        XCTAssertEqual(second.turns.first?.blocks.first?.id, "t0-u")
    }

    func testEmptyLeadingTurnDoesNotReportPhantomEarlierContentAndLargeMultiTurnConverges() {
        // Leading whitespace-only assistant chunk before 3 real turns must not create a phantom skipped turn.
        var leadingBlankItems: [AgentFeedItem] = [
            AgentFeedItem(id: "blank0", kind: .assistant, text: "   \n  ")
        ]
        for t in 0..<3 {
            leadingBlankItems.append(AgentFeedItem(id: "u\(t)", kind: .user, text: "User \(t)"))
            leadingBlankItems.append(AgentFeedItem(id: "a\(t)", kind: .assistant, text: "Reply \(t)"))
        }
        let builtBlank = FeedPresentation.build(
            items: leadingBlankItems,
            options: .init(maxTailTurns: FeedWindowState.defaultVisibleTurns, maxTailBlocks: FeedWindowState.defaultMaxBlocks)
        )
        XCTAssertEqual(builtBlank.turns.count, 3)
        XCTAssertEqual(builtBlank.skippedEarlierTurnCount, 0)
        XCTAssertEqual(builtBlank.skippedEarlierBlockCount, 0)
        XCTAssertEqual(builtBlank.skippedEarlierItemCount, 0)
        XCTAssertFalse(builtBlank.hasSkippedEarlierContent)

        // Mixed multi-turn history: 8 turns where Turn 0 is huge (20 blocks) and Turns 1..7 have 2 blocks each (34 total).
        var mixedItems: [AgentFeedItem] = [AgentFeedItem(id: "m0-u", kind: .user, text: "Big turn 0")]
        for i in 0..<19 {
            mixedItems.append(AgentFeedItem(id: "m0-a\(i)", kind: .assistant, text: "M0 step \(i)"))
        }
        for t in 1..<8 {
            mixedItems.append(AgentFeedItem(id: "m\(t)-u", kind: .user, text: "Turn \(t)"))
            mixedItems.append(AgentFeedItem(id: "m\(t)-a", kind: .assistant, text: "Reply \(t)"))
        }
        let fullMixed = FeedPresentation.build(items: mixedItems)
        let totalBlocks = fullMixed.turns.reduce(0) { $0 + $1.blocks.count }
        XCTAssertEqual(totalBlocks, 34)

        var window = FeedWindowState()
        var previousShown = 0
        var steps = 0
        while true {
            steps += 1
            XCTAssertLessThan(steps, 10, "loadMoreOlder must converge rapidly")
            let res = FeedPresentation.build(
                items: mixedItems,
                options: .init(maxTailTurns: window.visibleTurns, maxTailBlocks: window.maxBlocks)
            )
            let shown = res.turns.reduce(0) { $0 + $1.blocks.count }
            XCTAssertGreaterThan(shown, previousShown, "Each loadMoreOlder step must reveal at least one block")
            XCTAssertEqual(shown + res.skippedEarlierBlockCount, totalBlocks)
            previousShown = shown
            if !res.hasSkippedEarlierContent {
                XCTAssertEqual(shown, totalBlocks)
                XCTAssertEqual(res.turns.first?.blocks.first?.id, "m0-u")
                break
            }
            window.loadMoreOlder()
        }
    }

    // MARK: - Per-Session Channel Isolation & Remote Monotonic Protection

    @MainActor
    func testLiveOutputPerSessionChannelsIsolateBackgroundUpdatesAndRejectStaleRemoteSnapshots() {
        let live = LiveOutput()
        let channelA = live.feedChannel(for: "A")
        let channelB = live.feedChannel(for: "B")

        var hitsA = 0
        var hitsB = 0
        var bag = Set<AnyCancellable>()
        channelA.objectWillChange.sink { _ in hitsA += 1 }.store(in: &bag)
        channelB.objectWillChange.sink { _ in hitsB += 1 }.store(in: &bag)

        // Background updates to B, C, and Codex/Claude `text` cause ZERO notifications on A!
        live.text["codex-1"] = "streaming text"
        live.setFeed([AgentFeedItem(id: "b1", kind: .assistant, text: "B chunk 1")], for: "B")
        live.setFeed([AgentFeedItem(id: "c1", kind: .assistant, text: "C chunk 1")], for: "C")
        XCTAssertEqual(hitsA, 0)
        XCTAssertEqual(hitsB, 1)

        // Updating A notifies only A
        live.setFeed([AgentFeedItem(id: "a1", kind: .assistant, text: "A chunk 1")], for: "A")
        XCTAssertEqual(hitsA, 1)
        XCTAssertEqual(hitsB, 1)

        // Remote stale snapshot protection within same epoch
        let snapRev5 = HostAPI.SessionFeedSnapshot(
            sessionID: "remote-1",
            revision: 5,
            items: [AgentFeedItem(id: "r5", kind: .assistant, text: "rev 5")]
        )
        let snapRev3 = HostAPI.SessionFeedSnapshot(
            sessionID: "remote-1",
            revision: 3,
            items: [AgentFeedItem(id: "r3", kind: .assistant, text: "stale rev 3")]
        )
        let snapNewEpochRev1 = HostAPI.SessionFeedSnapshot(
            sessionID: "remote-1",
            revision: 1,
            items: [AgentFeedItem(id: "e2r1", kind: .assistant, text: "new epoch rev 1")]
        )

        live.applyRemoteFeed(snapRev5, epoch: 1)
        XCTAssertEqual(live.feedState(for: "remote-1").revision, 5)

        // Stale lower revision in same epoch is ignored
        live.applyRemoteFeed(snapRev3, epoch: 1)
        XCTAssertEqual(live.feedState(for: "remote-1").revision, 5)
        XCTAssertEqual(live.feedState(for: "remote-1").items.first?.id, "r5")

        // New connection epoch resets revision floor
        live.applyRemoteFeed(snapNewEpochRev1, epoch: 2)
        XCTAssertEqual(live.feedState(for: "remote-1").revision, 1)
        XCTAssertEqual(live.feedState(for: "remote-1").items.first?.id, "e2r1")
    }

    // MARK: - Markdown Parser

    func testFeedMarkdownParsesBlocksInlinesCodeFencesAndPreservesSnakeCase() {
        let md = """
        Yes, it was **49 KB** in `ymux_read_goal` with `snake_case_name` and snake_case_bare.

        #### What to change

        1. Keep the `file://` link from [the spec](https://example.com/a(b)).
        2. Show *italic* text.

        - Bullet one
          - Nested bullet

        ```swift
        if let path = extractOutputFilePath(from: raw) {
            item.outputFile = path
        }
        ```

        Done.
        """

        let segments = FeedMarkdown.parse(md)
        XCTAssertEqual(segments.count, 3)

        guard case .prose(let topBlocks) = segments[0] else { return XCTFail("Expected leading prose") }
        XCTAssertEqual(topBlocks.count, 6)
        if case .heading(let level, _) = topBlocks[1] {
            XCTAssertEqual(level, 4)
        } else {
            XCTFail("Expected heading")
        }
        if case .listItem(let ordered, let ordinal, let depth, _) = topBlocks[2] {
            XCTAssertTrue(ordered)
            XCTAssertEqual(ordinal, 1)
            XCTAssertEqual(depth, 0)
        } else {
            XCTFail("Expected ordered list item")
        }
        if case .listItem(let ordered, _, let depth, _) = topBlocks[5] {
            XCTAssertFalse(ordered)
            XCTAssertEqual(depth, 1)
        } else {
            XCTFail("Expected nested unordered list item")
        }

        // Verify snake_case_bare did NOT turn into emphasis
        if case .paragraph(let inlines) = topBlocks[0] {
            XCTAssertTrue(inlines.contains(where: {
                if case .text(let s) = $0 { return s.contains("snake_case_bare") }
                return false
            }))
        }

        guard case .codeBlock(let lang, let code) = segments[1] else { return XCTFail("Expected codeBlock") }
        XCTAssertEqual(lang, "swift")
        XCTAssertTrue(code.contains("item.outputFile = path"))

        guard case .prose(let tailBlocks) = segments[2] else { return XCTFail("Expected trailing prose") }
        XCTAssertEqual(tailBlocks.count, 1)
    }

    func testFeedMarkdownParsesTables() throws {
        func table(_ text: String) -> FeedMarkdown.Table? {
            for case .prose(let blocks) in FeedMarkdown.parse(text) { for case .table(let table) in blocks { return table } }
            return nil
        }
        let parsed = try XCTUnwrap(table("Results:\n| Command | Exit | Note |\n|:---|---:|:-:|\n| `a \\| b` | 0 | **ok** |\n| short |\n| 1 | 2 | 3 | 4 |\nAfter."))
        XCTAssertEqual(parsed.alignments, [.leading, .trailing, .center])
        XCTAssertEqual(parsed.header, [[.text("Command")], [.text("Exit")], [.text("Note")]])
        // A cell too few is empty and one too many is dropped, as on GitHub; an escaped bar stays in its cell.
        XCTAssertEqual(parsed.rows, [[[.code("a | b")], [.text("0")], [.strong([.text("ok")])]], [[.text("short")], [], []], [[.text("1")], [.text("2")], [.text("3")]]])
        XCTAssertEqual(table("a | b\n--|--\n1<br>2 | 3")?.rows, [[[.text("1\u{2028}2")], [.text("3")]]])
        // What isn't a table, or not yet while it streams in.
        for text in ["| a | b |", "| a | b |\n|---|", "a | b\nc | d", "text\n---\nmore", "```\n| a |\n|---|\n```"] { XCTAssertNil(table(text), text) }
        guard case .prose(let blocks) = FeedMarkdown.parse("Before\n| a |\n|---|\n| 1 |\n\nAfter")[0] else { return XCTFail("Expected prose") }
        XCTAssertEqual(blocks.count, 3)
    }

    func testFilterAutoExpandsFailedToolWhenCommandHiddenByErrorFirstLine() {
        let items: [AgentFeedItem] = [
            AgentFeedItem(id: "u1", kind: .user, text: "Check rg"),
            AgentFeedItem(
                id: "f1",
                kind: .tool,
                text: "run_command",
                title: "Search tool code",
                subtitle: "rg -n call_mcp_tool Sources/",
                toolStatus: .failed,
                output: "zsh: command not found: rg\nexit status 127"
            ),
            AgentFeedItem(id: "t2", kind: .tool, text: "read_file", title: "Read A.swift", toolStatus: .completed)
        ]

        let res = FeedPresentation.build(items: items, options: FeedPresentation.Options(filterQuery: "rg -n"))
        XCTAssertEqual(res.totalRawMatchCount, 1)
        XCTAssertTrue(res.autoExpandedGroupIDs.contains("group:f1"))
        // Because a failed row's collapsed header displays firstErrorLine instead of subtitle,
        // matching the hidden subtitle ("rg -n") must auto-expand the row.
        XCTAssertTrue(res.autoExpandedRowIDs.contains("f1"))
    }

    func testFeedStampContrastAcrossPanelThemes() {
        for theme in WorkspaceTheme.allCases {
            let panel = theme.agentPanelTheme()
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(panel.color(.secondaryText), panel.background), 4.5, theme.id)
            XCTAssertGreaterThanOrEqual(WorkspaceTheme.contrast(panel.color(.mutedText), panel.background), 3.0, theme.id)
        }
    }

    func testEveryKnownBlockAndRowHasSecondsWithoutSuppressingRepeats() throws {
        let morning = try Date("2026-12-30T09:47:13Z", strategy: .iso8601)
        let base = try Date("2026-12-30T11:59:55Z", strategy: .iso8601)
        func at(_ seconds: Double) -> Date { base.addingTimeInterval(seconds) }
        var items: [AgentFeedItem] = [
            .init(id: "m", kind: .user, text: "Morning", timestamp: morning),
            .init(id: "u", kind: .user, text: "Prompt", timestamp: base),
            .init(id: "th", kind: .thought, text: "Check", timestamp: base),
            .init(id: "read", kind: .tool, text: "read_file", toolStatus: .completed, timestamp: at(1)),
            .init(id: "a", kind: .assistant, text: "Mid", timestamp: at(2)),
            .init(id: "bg", kind: .background, text: "Worker", title: "Check", toolStatus: .completed, timestamp: at(5)),
            .init(id: "s", kind: .status, text: "Status", timestamp: at(7206)),
            .init(id: "c", kind: .compaction, title: "Compact", timestamp: at(7207)),
            .init(id: "unknown", kind: .tool, text: "search", timestampKnown: false),
            .init(id: "reply", kind: .assistant, text: "Done", timestamp: at(43205))
        ]
        items[3].durationMs = 2000
        let turns = FeedPresentation.build(items: items).turns
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        for identifier in ["en_US", "en_US_POSIX", "en_GB"] {
            let formatter = FeedStampFormatter(locale: Locale(identifier: identifier), timeZone: utc)
            let stamps = formatter.stamps(for: turns, today: base)
            for block in turns.flatMap(\.blocks) where block.startTime != nil {
                let s = try XCTUnwrap(stamps[block.id])
                XCTAssertNotNil(s.full)
                XCTAssertEqual(s.short.count, 8, identifier)
                XCTAssertEqual(s.seconds.count, 3, identifier)
                XCTAssertFalse(s.full?.contains("AM") == true || s.full?.contains("PM") == true, identifier)
                XCTAssertFalse(s.header?.contains("AM") == true || s.header?.contains("PM") == true, identifier)
            }
            XCTAssertEqual(stamps["m"]?.short, "09:47:13", identifier)
            XCTAssertEqual(stamps["m"]?.header, "09:47:13", identifier)
            XCTAssertEqual(stamps["u"]?.header, "11:59:55", identifier)
            let group = try XCTUnwrap(stamps["group:th"])
            XCTAssertEqual(group.short, "11:59:55", identifier)
            XCTAssertEqual(group.dimming, .second, identifier)
            XCTAssertEqual(group.rows["th"]?.short, "11:59:55", identifier)
            XCTAssertEqual(group.rows["read"]?.short, "11:59:56", identifier)
            XCTAssertEqual(group.rows["read"]?.dimming, .minute, identifier)
            XCTAssertEqual(group.arrow, "→ 11:59:58", identifier)
            XCTAssertTrue(group.arrowHelp?.contains("ended") == true, identifier)
            XCTAssertEqual(stamps["a"]?.dimming, .minute, identifier)
            // 24-hour clock needs no midday AM/PM header and renders afternoon hours in 13–23.
            XCTAssertEqual(stamps["bg"]?.short, "12:00:00", identifier)
            XCTAssertNil(stamps["bg"]?.header, identifier)
            XCTAssertEqual(stamps["s"]?.short, "14:00:01", identifier)
            XCTAssertEqual(stamps["s"]?.full, "14:00:01", identifier)
            XCTAssertEqual(stamps["unknown"]?.short, "—", identifier)
            XCTAssertEqual(stamps["reply"]?.short, "00:00:00", identifier)
            XCTAssertTrue(stamps["reply"]?.header?.contains("Dec") == true, identifier)
            XCTAssertTrue(stamps["reply"]?.header?.hasSuffix("00:00:00") == true, identifier)
            // Crossing midnight into `today` still shows the date in the boundary header.
            let intoToday = formatter.stamps(for: turns, today: at(43205))
            XCTAssertTrue(intoToday["reply"]?.header?.contains("Dec") == true, identifier)
            XCTAssertTrue(intoToday["reply"]?.header?.hasSuffix("00:00:00") == true, identifier)
        }
        let us = FeedStampFormatter(locale: Locale(identifier: "en_US_POSIX"), timeZone: utc)
        items[3].durationMs = nil
        let startOnly = us.stamps(for: FeedPresentation.build(items: items).turns)
        XCTAssertEqual(startOnly["group:th"]?.arrow, "→ 11:59:56")
        XCTAssertTrue(startOnly["group:th"]?.arrowHelp?.contains("started") == true)
        items[3].toolStatus = .inProgress
        XCTAssertNil(us.stamps(for: FeedPresentation.build(items: items).turns)["group:th"]?.arrow)
        for i in items.indices { items[i].timestampKnown = false }
        let missing = us.stamps(for: FeedPresentation.build(items: items).turns)
        XCTAssertEqual(missing.values.compactMap(\.header), ["Time not recorded", "Time not recorded"])
        XCTAssertTrue(missing.values.allSatisfy { $0.short.isEmpty && $0.rows.values.allSatisfy { $0.short.isEmpty } })
    }

    // MARK: - Step Timestamps & Cross-Day Formatting (#521)

    func testStepTimestampsRespectKnownFlagAndCrossDayFormatting() {
        var cal = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        cal.timeZone = utc
        let locale = Locale(identifier: "en_US_POSIX")

        let ref = cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 15, minute: 0, second: 0))!
        let sameDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 12, minute: 41, second: 8))!
        let prevDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 9, minute: 15, second: 0))!
        let prevYear = cal.date(from: DateComponents(year: 2025, month: 11, day: 5, hour: 8, minute: 30, second: 0))!

        let sameLabel = FeedFormatting.formatTimestamp(sameDay, relativeTo: ref, calendar: cal, locale: locale, timeZone: utc)
        XCTAssertTrue(sameLabel.contains("12:41"), "Same-day label should show time: \(sameLabel)")
        XCTAssertFalse(sameLabel.contains("Dec"), "Same-day label should omit month/day: \(sameLabel)")

        let prevDayLabel = FeedFormatting.formatTimestamp(prevDay, relativeTo: ref, calendar: cal, locale: locale, timeZone: utc)
        XCTAssertTrue(prevDayLabel.contains("Dec") && prevDayLabel.contains("28"), "Cross-day label should include month and day: \(prevDayLabel)")

        let prevYearLabel = FeedFormatting.formatTimestamp(prevYear, relativeTo: ref, calendar: cal, locale: locale, timeZone: utc)
        XCTAssertTrue(prevYearLabel.contains("2025"), "Cross-year label should include year: \(prevYearLabel)")

        let full = FeedFormatting.formatFullTimestamp(sameDay, locale: locale, timeZone: utc)
        XCTAssertTrue(full.contains("12:41:08"), "Full tooltip should include seconds: \(full)")

        let range = FeedFormatting.formatTimestampRange(start: prevDay, end: sameDay, locale: locale, timeZone: utc)
        XCTAssertTrue(range.contains("–"), "Multi-step range tooltip should show start – end: \(range)")

        // Live items expose timestamps; replay items (`timestampKnown: false`) MUST expose nil timestamps.
        let liveItems: [AgentFeedItem] = [
            AgentFeedItem(id: "u-live", kind: .user, text: "Live prompt", timestamp: sameDay, timestampKnown: true),
            AgentFeedItem(id: "t1-live", kind: .tool, text: "read_file", title: "Read A.swift", toolStatus: .completed, timestamp: sameDay, timestampKnown: true),
            AgentFeedItem(id: "t2-live", kind: .tool, text: "read_file", title: "Read B.swift", toolStatus: .completed, timestamp: sameDay.addingTimeInterval(65), timestampKnown: true),
            AgentFeedItem(id: "cmp-live", kind: .compaction, title: "Context compacted", subtitle: "94k → 27k tokens", timestamp: sameDay.addingTimeInterval(70), timestampKnown: true),
            AgentFeedItem(id: "a-live", kind: .assistant, text: "Live answer", timestamp: sameDay.addingTimeInterval(80), timestampKnown: true)
        ]
        let liveBuilt = FeedPresentation.build(items: liveItems)
        guard case .workGroup(let liveGroup) = liveBuilt.turns[0].blocks[1] else { return XCTFail("Expected group") }
        XCTAssertEqual(liveGroup.timestamp, sameDay)
        XCTAssertEqual(liveGroup.lastTimestamp, sameDay.addingTimeInterval(65))
        guard case .compaction(_, _, let cmpTS) = liveBuilt.turns[0].blocks[2] else { return XCTFail("Expected compaction") }
        XCTAssertEqual(cmpTS, sameDay.addingTimeInterval(70))
        guard case .assistant(_, _, let aTS) = liveBuilt.turns[0].blocks[3] else { return XCTFail("Expected assistant") }
        XCTAssertEqual(aTS, sameDay.addingTimeInterval(80))

        let replayItems: [AgentFeedItem] = [
            AgentFeedItem(id: "u-rep", kind: .user, text: "Replayed prompt", timestamp: sameDay, timestampKnown: false),
            AgentFeedItem(id: "t1-rep", kind: .tool, text: "read_file", title: "Read A.swift", toolStatus: .completed, timestamp: sameDay, timestampKnown: false),
            AgentFeedItem(id: "t2-rep", kind: .tool, text: "read_file", title: "Read B.swift", toolStatus: .completed, timestamp: sameDay, timestampKnown: false),
            AgentFeedItem(id: "bg-rep", kind: .background, text: "Subagent", title: "Subagent", toolStatus: .completed, timestamp: sameDay, timestampKnown: false),
            AgentFeedItem(id: "st-rep", kind: .status, text: "Note", timestamp: sameDay, timestampKnown: false),
            AgentFeedItem(id: "a-rep", kind: .assistant, text: "Replayed answer", timestamp: sameDay, timestampKnown: false)
        ]
        let replayBuilt = FeedPresentation.build(items: replayItems)
        guard case .user(_, let repUser, _) = replayBuilt.turns[0].blocks[0] else { return XCTFail("Expected user") }
        XCTAssertFalse(repUser.hasKnownTimestamp)
        guard case .workGroup(let repGroup) = replayBuilt.turns[0].blocks[1] else { return XCTFail("Expected group") }
        XCTAssertNil(repGroup.timestamp)
        XCTAssertNil(repGroup.lastTimestamp)
        XCTAssertTrue(repGroup.rows.allSatisfy { $0.timestamp == nil })
        guard case .background(_, _, _, _, let bgTS) = replayBuilt.turns[0].blocks[2] else { return XCTFail("Expected background") }
        XCTAssertNil(bgTS)
        guard case .status(_, _, _, let stTS) = replayBuilt.turns[0].blocks[3] else { return XCTFail("Expected status") }
        XCTAssertNil(stTS)
        guard case .assistant(_, _, let repATS) = replayBuilt.turns[0].blocks[4] else { return XCTFail("Expected assistant") }
        XCTAssertNil(repATS)
    }

    // MARK: - Tool Arguments Presentation, Details Guard & Filter (#521)

    func testToolArgumentsMarkHasDetailsAndParticipateInFilterAutoExpansion() {
        // 1. Argumentless tool with no output/diff/fullTarget must NOT report hasDetails = true.
        let bareTool = AgentFeedItem(id: "bare", kind: .tool, text: "custom_noop", title: "Noop", toolStatus: .completed)
        let bareBuilt = FeedPresentation.build(items: [bareTool])
        guard case .singleWork(let bareRow) = bareBuilt.turns[0].blocks[0] else { return XCTFail("Expected singleWork") }
        XCTAssertFalse(bareRow.hasArguments)
        XCTAssertFalse(bareRow.hasDetails)

        // 2. Tool with arguments but NO text output MUST report hasDetails = true so arguments can be inspected.
        let argsOnly = AgentFeedItem(
            id: "args-only",
            kind: .tool,
            text: "run_command",
            title: "Build package",
            subtitle: "swift build",
            toolStatus: .completed,
            arguments: "CommandLine: swift build\nBypassSandbox: true\nWaitMsBeforeAsync: 10000"
        )
        let other = AgentFeedItem(id: "r1", kind: .tool, text: "read_file", title: "Read X.swift", toolStatus: .completed)
        let built = FeedPresentation.build(items: [
            AgentFeedItem(id: "u1", kind: .user, text: "Run build"),
            argsOnly,
            other
        ])
        guard case .workGroup(let grp) = built.turns[0].blocks[1] else { return XCTFail("Expected group") }
        XCTAssertTrue(grp.rows[0].hasArguments)
        XCTAssertTrue(grp.rows[0].hasDetails)
        XCTAssertEqual(grp.rows[0].argumentsLines.count, 3)

        // 3. Filtering on a value present ONLY in `arguments` matches and auto-expands the group and row!
        let filtered = FeedPresentation.build(
            items: [AgentFeedItem(id: "u1", kind: .user, text: "Run build"), argsOnly, other],
            options: FeedPresentation.Options(filterQuery: "BypassSandbox: true")
        )
        XCTAssertEqual(filtered.totalRawMatchCount, 1)
        XCTAssertTrue(filtered.autoExpandedGroupIDs.contains("group:args-only"))
        XCTAssertTrue(filtered.autoExpandedRowIDs.contains("args-only"))
    }

    func testFormatToolArgumentsPreservesKeyFieldsAndBoundsLargeEditBodies() {
        XCTAssertNil(Coordinator.formatToolArguments([:], toolName: "read_file"))

        // Key parameters (including Bool vs Int distinction across macOS & Linux)
        let cmdFormatted = Coordinator.formatToolArguments([
            "CommandLine": "git status -sb",
            "BypassSandbox": true,
            "WaitMsBeforeAsync": 5000,
            "toolSummary": "Git status check"
        ], toolName: "run_command")
        XCTAssertNotNil(cmdFormatted)
        XCTAssertTrue(cmdFormatted!.contains("CommandLine: git status -sb"))
        XCTAssertTrue(cmdFormatted!.contains("BypassSandbox: true"))
        XCTAssertTrue(cmdFormatted!.contains("WaitMsBeforeAsync: 5000"))

        // Large write_file Content with diff is summarized instead of duplicating huge file text
        let bigBody = (1...60).map { "let line\($0) = \"\(String(repeating: "x", count: 20))\"" }.joined(separator: "\n")
        let writeWithDiff = Coordinator.formatToolArguments([
            "Path": "/tmp/BigFile.swift",
            "Overwrite": true,
            "Content": bigBody
        ], toolName: "write_file", hasDiff: true)
        XCTAssertNotNil(writeWithDiff)
        XCTAssertTrue(writeWithDiff!.contains("Path: /tmp/BigFile.swift"))
        XCTAssertTrue(writeWithDiff!.contains("Overwrite: true"))
        XCTAssertTrue(writeWithDiff!.contains("shown in diff"))
        XCTAssertLessThan(writeWithDiff!.count, 400)

        // MCP tool nested Arguments JSON and read_file line range are preserved
        let mcpFormatted = Coordinator.formatToolArguments([
            "ServerName": "ymux_4efdf013",
            "ToolName": "ymux_read_goal",
            "Arguments": ["goal_id": "goal-123", "include_ledger": true] as Object
        ], toolName: "call_mcp_tool")
        XCTAssertNotNil(mcpFormatted)
        XCTAssertTrue(mcpFormatted!.contains("ServerName: ymux_4efdf013"))
        XCTAssertTrue(mcpFormatted!.contains("ToolName: ymux_read_goal"))
        XCTAssertTrue(mcpFormatted!.contains("\"goal_id\" : \"goal-123\""))

        // Overall size limit truncates cleanly with marker
        let hugePrompt = String(repeating: "A", count: 8_000)
        let subFormatted = Coordinator.formatToolArguments([
            "Role": "Researcher",
            "TypeName": "research",
            "Prompt": hugePrompt
        ], toolName: "invoke_subagent")
        XCTAssertNotNil(subFormatted)
        XCTAssertTrue(subFormatted!.contains("Role: Researcher"))
        XCTAssertTrue(subFormatted!.contains("truncated"))
        XCTAssertLessThanOrEqual(subFormatted!.count, Coordinator.agyToolArgumentsLimit + 80)
    }
}
