import XCTest
import YmuxProtocol
@testable import YmuxCore

final class DiscussionActionChoicesTests: XCTestCase {
    private let action = "Pick a colour"
    private let choices = ActionChoices(options: ["**Sage green**", "Barn red", "Slate grey"])

    private func inquiry(_ id: String) -> GoalLedgerEntry {
        var entry = GoalLedgerEntry(author: "Lead", authorID: "lead", kind: "update", body: "", actions: [action])
        entry.id = id
        entry.actionChoices = [action: choices]
        return entry
    }

    func testDoneGoalDoesNotOfferChoicesEvenIfItKeepsItsRequests() {
        var goal = Goal(managerID: "lead", title: "Paint")
        goal.status = "done"
        goal.humanActions = [action]
        goal.humanActionChoices = [action: choices]
        XCTAssertNil(goal.choices(for: action))
    }

    func testAReplyOnlyMarksThePostingItAnswered() {
        var history = ActionChoiceHistory()
        history.record(entryID: "withdrawn", actions: [action], replyTo: nil, body: "")
        history.record(entryID: "asked-again", actions: [action], replyTo: nil, body: "")
        history.record(entryID: "reply", actions: [], replyTo: action, body: "Barn red")
        history.record(entryID: "asked-once-more", actions: [action], replyTo: nil, body: "")
        XCTAssertNil(history.replies["withdrawn"])
        XCTAssertEqual(history.replies["asked-again"]?[action], "Barn red")
        XCTAssertNil(history.replies["asked-once-more"])
        XCTAssertEqual(history.lastAsked[action], "asked-once-more")
    }

    func testOnlyTheLatestOpenRequestCanSendItsExactChoice() {
        let old = inquiry("old"), current = inquiry("current")
        var goal = Goal(managerID: "lead", title: "Paint")
        goal.humanActions = [action]
        goal.humanActionChoices = [action: choices]
        let resolve = { (entry: GoalLedgerEntry, selection: [String]) in
            DiscussionActionChoices.reply(goal: goal, entries: [old, current], entryID: entry.id, actionIndex: 0, selected: selection)
        }

        XCTAssertNil(resolve(old, ["Barn red"]))
        XCTAssertEqual(resolve(current, ["**Sage green**"])?.text, "**Sage green**")
        XCTAssertEqual(resolve(current, ["Barn red"])?.action, action)
        XCTAssertNil(resolve(current, ["Sage green"]))
        XCTAssertNil(resolve(current, []))
        XCTAssertNil(DiscussionActionChoices.reply(goal: goal, entries: [current], entryID: current.id, actionIndex: 1, selected: ["Barn red"]))
        XCTAssertNil(resolve(current, ["Barn red", "Slate grey"]))

        goal.humanActionChoices = [action: ActionChoices(options: choices.options, multiple: true)]
        XCTAssertEqual(resolve(current, ["Slate grey", "Barn red"])?.text, "- Barn red\n- Slate grey")
        goal.status = "done"
        XCTAssertNil(resolve(current, ["Barn red"]))
        goal.status = "active"
        goal.humanActions = []
        XCTAssertNil(resolve(current, ["Barn red"]))
    }
}
