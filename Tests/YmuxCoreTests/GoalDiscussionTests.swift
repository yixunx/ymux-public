import XCTest
@testable import YmuxCore

final class GoalDiscussionTests: XCTestCase {
    private func entries(_ count: Int) -> [GoalLedgerEntry] {
        (0..<count).map { GoalLedgerEntry(id: "entry-\($0)", author: "Author", authorID: "agent", kind: $0 == 0 ? "description" : "message", body: "Post \($0)") }
    }

    func testMiddleExpansionPreservesOrderAndEveryLiveEntryExactlyOnce() {
        var history = entries(53)
        history[3].deletedAt = Date(); history[51].deletedAt = Date()
        let initial = GoalDiscussion(entries: history, openActions: [])
        XCTAssertEqual(initial.entryCount, 51)
        XCTAssertEqual(initial.hiddenCount, 40)
        XCTAssertEqual(initial.leading.map(\.id), ["entry-0"])
        XCTAssertEqual(initial.trailing.map(\.id), history.filter { $0.deletedAt == nil }.suffix(10).map(\.id))
        let expanded = GoalDiscussion(entries: history, openActions: [], expandedCount: 20)
        XCTAssertEqual(expanded.hiddenCount, 20)
        XCTAssertEqual(expanded.leading, initial.leading)
        XCTAssertEqual(Array(expanded.trailing.suffix(10)), initial.trailing)
        let all = GoalDiscussion(entries: history, openActions: [], expandedCount: 40)
        XCTAssertEqual(all.hiddenCount, 0)
        XCTAssertEqual(all.leading, history.filter { $0.deletedAt == nil })
        XCTAssertTrue(all.trailing.isEmpty)
    }

    func testChoiceRepliesKeepTheDisplayedHistoryWhenTheyArrive() {
        let history = entries(18)
        var reply = GoalLedgerEntry(id: "choice-reply", author: "You", authorID: "human", kind: "reply", body: "Sage green")
        let initial = GoalDiscussion(entries: history, openActions: [])
        let pending = GoalDiscussion(entries: history, openActions: [], retainingHistoryForReplies: [reply.id])
        XCTAssertEqual(pending.hiddenCount, initial.hiddenCount)
        XCTAssertEqual(pending.trailing, initial.trailing, "a remote reply still on its way must not move the discussion")

        let replied = GoalDiscussion(entries: history + [reply], openActions: [], retainingHistoryForReplies: [reply.id])
        XCTAssertEqual(replied.hiddenCount, initial.hiddenCount)
        XCTAssertEqual(replied.leading, initial.leading)
        XCTAssertEqual(replied.trailing, initial.trailing + [reply], "the visible message above the request must not collapse")
        XCTAssertEqual(replied.expandedCount(revealing: history[7].id, current: 0), 1)

        let agentPost = GoalLedgerEntry(id: "new-post", author: "Lead", authorID: "agent", kind: "message", body: "I'll start painting.")
        let next = GoalDiscussion(entries: history + [reply, agentPost], openActions: [], retainingHistoryForReplies: [reply.id])
        XCTAssertEqual(next.hiddenCount, initial.hiddenCount + 1, "ordinary new posts keep the normal history limit")

        reply.deletedAt = Date()
        let deleted = GoalDiscussion(entries: history + [reply], openActions: [], retainingHistoryForReplies: [reply.id])
        XCTAssertEqual(deleted.trailing, initial.trailing)
    }

    /// #237: a search shows one old message and its neighbours, not everything after it.
    func testFocusShowsOnlyTheEntriesAroundAHiddenMessage() {
        let history = entries(1000), ids = history.map(\.id)
        var d = GoalDiscussion(entries: history, openActions: [], focus: "entry-400")
        XCTAssertEqual(d.leading.map(\.id), ["entry-0"])
        XCTAssertEqual(d.focused.map(\.id), Array(ids[398...402]))
        XCTAssertEqual(d.hiddenBeforeFocus, 397)
        XCTAssertEqual(d.hiddenCount, 989 - 402)
        XCTAssertEqual(d.trailing.map(\.id), Array(ids[990...]))
        XCTAssertTrue(d.isVisible("entry-400") && !d.isVisible("entry-403"))
        XCTAssertEqual(d.hiddenBeforeFocus + d.focused.count + d.hiddenCount + d.leading.count + d.trailing.count, 1000, "Every entry is counted once")
        // Next to the opening entry or the newest ones, there's no gap on that side.
        d = GoalDiscussion(entries: history, openActions: [], focus: "entry-1")
        XCTAssertEqual(d.focused.map(\.id), Array(ids[1...3]))
        XCTAssertEqual(d.hiddenBeforeFocus, 0)
        d = GoalDiscussion(entries: history, openActions: [], focus: "entry-988")
        XCTAssertEqual(d.focused.map(\.id), Array(ids[986...989]))
        XCTAssertEqual(d.hiddenCount, 0)
        // Already showing, deleted or unknown: nothing changes.
        let plain = GoalDiscussion(entries: history, openActions: [])
        for focus in ["entry-0", "entry-995", "nope"] {
            d = GoalDiscussion(entries: history, openActions: [], focus: focus)
            XCTAssertTrue(d.focused.isEmpty); XCTAssertEqual(d.hiddenCount, plain.hiddenCount)
        }
        // "Show earlier" still works around it.
        d = GoalDiscussion(entries: history, openActions: [], expandedCount: 20, focus: "entry-400")
        XCTAssertEqual(d.trailing.first?.id, "entry-970")
        XCTAssertEqual(d.hiddenCount, 969 - 402)
    }

    func testSessionHistoryRendersHiddenSearchMatchWithContextAndKeepsRecentMessages() {
        let history = entries(100), ids = history.map(\.id)
        let initial = GoalDiscussion(entries: history, openActions: [], recentCount: 30, keepsOpeningEntry: false)
        XCTAssertTrue(initial.leading.isEmpty)
        XCTAssertEqual(initial.hiddenCount, 70)
        XCTAssertEqual(initial.trailing.map(\.id), Array(ids[70...]))
        XCTAssertEqual(initial.expandedCount(revealing: ids[0], current: 0), 70)

        let focused = GoalDiscussion(entries: history, openActions: [], focus: ids[0], recentCount: 30, keepsOpeningEntry: false)
        XCTAssertEqual(focused.focused.map(\.id), Array(ids[0...2]))
        XCTAssertEqual(focused.hiddenBeforeFocus, 0)
        XCTAssertEqual(focused.hiddenCount, 67)
        XCTAssertEqual(focused.trailing, initial.trailing)

        let expanded = GoalDiscussion(entries: history, openActions: [], expandedCount: 20, focus: ids[40], recentCount: 30, keepsOpeningEntry: false)
        XCTAssertEqual(expanded.focused.map(\.id), Array(ids[38...42]))
        XCTAssertEqual(expanded.hiddenBeforeFocus, 38)
        XCTAssertEqual(expanded.hiddenCount, 7)
        XCTAssertEqual(expanded.trailing.map(\.id), Array(ids[50...]))
    }

    func testDiscussionSearchExcludesInlineAppsButKeepsLiteralUserCode() {
        let block = """
        ```ymux-app
        {"path":"private-source.html","title":"Widget label"}
        ```
        """
        let history = [
            GoalLedgerEntry(id: "app", author: "Lead", authorID: "agent", kind: "message", body: "Text **before**.\n\n" + block + "\n\nText after."),
            GoalLedgerEntry(id: "invalid", author: "Lead", authorID: "agent", kind: "update", body: "```ymux-app\nmalformed file path\n```"),
            GoalLedgerEntry(id: "example", author: "You", authorID: "human", kind: "reply", body: block)
        ]
        XCTAssertEqual(DiscussionSearch.matches(history, query: "TEXT BEFORE"), ["app"])
        XCTAssertEqual(DiscussionSearch.matches(history, query: "text after"), ["app"])
        XCTAssertEqual(DiscussionSearch.matches(history, query: "widget label"), ["example"])
        XCTAssertEqual(DiscussionSearch.matches(history, query: "private-source.html"), ["example"])
        XCTAssertEqual(DiscussionSearch.matches(history, query: "malformed file path"), [])
    }

    func testSearchFindsLiveEntriesAndIgnoresMarkdownEmphasis() {
        var history = [
            GoalLedgerEntry(id: "a", author: "Lead", authorID: "x", kind: "message", body: "Use the **Blue** theme"),
            GoalLedgerEntry(id: "b", author: "Lead", authorID: "x", kind: "message", body: "Ask `the blue` question", actions: ["Choose RED"]),
            GoalLedgerEntry(id: "c", author: "You", authorID: "human", kind: "reply", body: "deleted blue"),
            GoalLedgerEntry(id: "d", author: "You", authorID: "human", kind: "reply", body: "Yes", quotedAction: "Pick a shade of Blue"),
            GoalLedgerEntry(id: "e", author: "Lead", authorID: "x", kind: "message", body: "中文 内容"),
        ]
        history[2].deletedAt = Date()
        XCTAssertEqual(DiscussionSearch.matches(history, query: "blue"), ["a", "b", "d"])
        XCTAssertEqual(DiscussionSearch.matches(history, query: "the blue"), ["a", "b"], "Across emphasis marks")
        XCTAssertEqual(DiscussionSearch.matches(history, query: "**Blue**"), ["a"], "Typed markup still matches")
        XCTAssertEqual(DiscussionSearch.matches(history, query: "choose red"), ["b"])
        XCTAssertEqual(DiscussionSearch.matches(history, query: "内容"), ["e"])
        let accented = [GoalLedgerEntry(id: "f", author: "Lead", authorID: "x", kind: "message", body: "Le café et 中文 Text")]
        XCTAssertEqual(DiscussionSearch.matches(accented, query: "CAFÉ"), ["f"], "Non-ASCII case folds")
        XCTAssertEqual(DiscussionSearch.matches(accented, query: "中文 TEXT"), ["f"], "ASCII case folds next to Chinese")
        XCTAssertEqual(DiscussionSearch.matches(accented, query: "cafe"), [], "Accents count, as on the page")
        XCTAssertEqual(DiscussionSearch.matches(history, query: "you"), ["d"], "The author, as the page shows it")
        XCTAssertEqual(DiscussionSearch.matches(history, query: ""), [])
        XCTAssertEqual(DiscussionSearch.matches(history, query: "blue", isCancelled: { true }), [])
    }

    func testShowEarlierRevealsTheNewestHiddenMessagesFirst() {
        let history = entries(61), ids = history.map(\.id)
        let initial = GoalDiscussion(entries: history, openActions: [])
        XCTAssertEqual(initial.hiddenCount, 50)
        let once = GoalDiscussion(entries: history, openActions: [], expandedCount: 20)
        XCTAssertEqual(once.leading.map(\.id), ["entry-0"])
        XCTAssertEqual(once.trailing.map(\.id), Array(ids[31...]))
        XCTAssertEqual(once.hiddenCount, 30)
        let twice = GoalDiscussion(entries: history, openActions: [], expandedCount: 40)
        XCTAssertEqual(twice.trailing.map(\.id), Array(ids[11...]))
        XCTAssertEqual(twice.hiddenCount, 10)
        XCTAssertEqual(GoalDiscussion(entries: history, openActions: [], expandedCount: 60).leading.map(\.id), ids)
    }

    func testEmptyShortAndBoundaryThreadsNeverLoseEntries() {
        for count in [0, 1, 10, 11, 12] {
            let history = entries(count), view = GoalDiscussion(entries: history, openActions: [], expandedCount: -1)
            XCTAssertEqual(view.hiddenCount, max(0, count - 11))
            XCTAssertEqual(view.leading.count + view.trailing.count + view.hiddenCount, count)
            XCTAssertEqual(Set((view.leading + view.trailing).map(\.id)).count, view.leading.count + view.trailing.count)
        }
        var deleted = entries(2); deleted[0].deletedAt = Date(); deleted[1].deletedAt = Date()
        XCTAssertEqual(GoalDiscussion(entries: deleted, openActions: []).entryCount, 0)
    }

    func testOpenActionsPointAtTheirLatestLiveSourceWhenHiddenOrDeleted() {
        var history = entries(35)
        history[1].actions = ["Hidden", "Repeated"]
        history[30].actions = ["Visible"]
        history[32].actions = ["Repeated"]
        history[32].deletedAt = Date()
        let actions = ["Hidden", "Repeated", "Visible", "Missing source"]
        let collapsed = GoalDiscussion(entries: history, openActions: actions)
        XCTAssertEqual(collapsed.openActions, [
            .init(action: "Hidden", sourceID: "entry-1"), .init(action: "Repeated", sourceID: nil),
            .init(action: "Visible", sourceID: "entry-30"), .init(action: "Missing source", sourceID: nil),
        ])
        XCTAssertFalse(collapsed.isVisible("entry-1"))
        XCTAssertTrue(collapsed.isVisible("entry-30"))
        XCTAssertEqual(GoalDiscussion(entries: history, openActions: []).openActions, [])
    }

    func testRevealingAnActionSourceExpandsJustEnoughAndNeverCollapses() {
        var history = entries(53)
        history[3].deletedAt = Date()
        let initial = GoalDiscussion(entries: history, openActions: [])
        for id in ["entry-0", "entry-50"] { XCTAssertEqual(initial.expandedCount(revealing: id, current: 0), 0) }
        XCTAssertNil(initial.expandedCount(revealing: "entry-3", current: 0))
        XCTAssertNil(initial.expandedCount(revealing: "absent", current: 0))
        for id in ["entry-1", "entry-25", "entry-42"] {
            let expansion = try! XCTUnwrap(initial.expandedCount(revealing: id, current: 0))
            let revealed = GoalDiscussion(entries: history, openActions: [], expandedCount: expansion)
            XCTAssertTrue(revealed.isVisible(id), id)
            XCTAssertFalse(GoalDiscussion(entries: history, openActions: [], expandedCount: expansion - 1).isVisible(id), id)
            XCTAssertTrue(initial.trailing.allSatisfy { revealed.isVisible($0.id) }, id)
        }
        let expanded = GoalDiscussion(entries: history, openActions: [], expandedCount: 30)
        XCTAssertEqual(expanded.expandedCount(revealing: "entry-20", current: 30), 30)
    }

    func testNewEntriesAndDeletesUpdateCountsWithoutDiscardingExpansion() {
        var history = entries(50)
        let before = GoalDiscussion(entries: history, openActions: [], expandedCount: 20)
        history.append(GoalLedgerEntry(id: "new", author: "You", authorID: "human", kind: "reply", body: "New reply"))
        let after = GoalDiscussion(entries: history, openActions: [], expandedCount: 20)
        XCTAssertEqual(after.leading, before.leading)
        XCTAssertEqual(after.hiddenCount, before.hiddenCount + 1)
        XCTAssertEqual(after.trailing.last?.id, "new")
        XCTAssertEqual(after.lastAuthorID, "human")
        history[50].deletedAt = Date()
        XCTAssertEqual(GoalDiscussion(entries: history, openActions: [], expandedCount: 20).hiddenCount, before.hiddenCount)
    }

    func testVisibleEntriesMatchesLeadingFocusedAndTrailingInOrder() {
        var history = entries(120)
        history[5].deletedAt = Date()
        history[118].deletedAt = Date()
        let focused = GoalDiscussion(entries: history, openActions: [], focus: "entry-40")
        XCTAssertEqual(
            focused.visibleEntries.map(\.id),
            (focused.leading + focused.focused + focused.trailing).map(\.id)
        )
        XCTAssertEqual(focused.visibleEntries.count, 1 + 5 + 10)
        XCTAssertFalse(focused.visibleEntries.contains(where: { $0.deletedAt != nil }))
    }
}
