import XCTest
import YmuxProtocol

/// A request's fixed answers on the wire (#400): the reply a choice makes, which options a reply
/// chose, and older clients and hosts that don't know the field.
final class ActionChoicesProtocolTests: XCTestCase {
    private let layout = ActionChoices(options: ["A list in the card", "B a block of its own", "C the page's panel"])

    func testAChoiceRepliesWithTheOptionsText() {
        XCTAssertEqual(layout.reply(choosing: [1]), "B a block of its own")
        let fixes = ActionChoices(options: ["#396", "#398", "#399"], multiple: true)
        XCTAssertEqual(fixes.reply(choosing: [2, 0, 2]), "- #396\n- #399", "in the options' order, once each")
        XCTAssertEqual(fixes.reply(choosing: [1]), "- #398")
        XCTAssertNil(fixes.reply(choosing: []))
        XCTAssertNil(layout.reply(choosing: []))
        XCTAssertNil(layout.reply(choosing: [3]))
        XCTAssertEqual(layout.reply(choosing: [0, 2]), "A list in the card", "a single choice keeps only the first")
    }

    func testWhichOptionsAReplyChose() {
        XCTAssertEqual(layout.chosen(by: "B a block of its own"), [1])
        XCTAssertEqual(layout.chosen(by: "B a block of its own\n\nand move Snooze down"), [1])
        let fixes = ActionChoices(options: ["#396", "#398", "#399"], multiple: true)
        XCTAssertEqual(fixes.chosen(by: "- #396\n- #399\n\nship it"), [0, 2])
        XCTAssertEqual(ActionChoices(options: ["- A", "B"]).chosen(by: "- A"), [0])
        XCTAssertEqual(layout.chosen(by: "Neither, let's talk"), [])
        XCTAssertEqual(layout.chosen(by: "I'd say B a block of its own"), [], "only an option's own line counts")
    }

    func testTheHostListsTheFeature() {
        XCTAssertTrue(HostAPI.features.contains("goal.actionChoices"))
    }

    /// An older host sends no choices: they decode as none. An older client decodes a new host's
    /// goals and entries, ignoring the field.
    func testOlderHostsAndClientsInterwork() throws {
        let decoder = HostJSON.decoder(), encoder = HostJSON.encoder()
        var summary = HostAPI.GoalSummary(id: "g", title: "T", status: "active", viewStatus: "active", phase: "needsYou", phaseTitle: "Needs you", needsYouCount: 1,
                                          humanActions: ["Pick a layout"], unseen: false, unseenUpdates: false, unseenReviewReplies: false, running: false, starred: false,
                                          attentionNote: nil, projectIDs: [], projectName: nil, lead: nil, order: 0, updatedAt: Date(timeIntervalSince1970: 0), finishedAt: nil)
        var old = try JSONSerialization.jsonObject(with: encoder.encode(summary)) as! [String: Any]
        XCTAssertNil(old["actionChoices"])
        old.removeValue(forKey: "actionChoices")
        XCTAssertNil(try decoder.decode(HostAPI.GoalSummary.self, from: JSONSerialization.data(withJSONObject: old)).actionChoices)

        summary.actionChoices = ["Pick a layout": layout]
        let data = try encoder.encode(summary)
        XCTAssertEqual(try decoder.decode(HostAPI.GoalSummary.self, from: data).actionChoices, ["Pick a layout": layout])
        struct OldSummary: Decodable { let id: String; let humanActions: [String] }
        XCTAssertEqual(try decoder.decode(OldSummary.self, from: data).humanActions, ["Pick a layout"])

        var entry = HostAPI.Entry(id: "e", author: "Lead", authorID: "s", kind: "message", markdown: "Which?", actions: ["Pick a layout"], quotedAction: nil,
                                  createdAt: Date(timeIntervalSince1970: 0), editedAt: nil, deletedAt: nil, revision: 0)
        XCTAssertNil(try decoder.decode(HostAPI.Entry.self, from: encoder.encode(entry)).actionChoices)
        entry.actionChoices = ["Pick a layout": layout]
        let entryData = try encoder.encode(entry)
        XCTAssertEqual(try decoder.decode(HostAPI.Entry.self, from: entryData).actionChoices?["Pick a layout"], layout)
        struct OldEntry: Decodable { let id: String; let actions: [String] }
        XCTAssertEqual(try decoder.decode(OldEntry.self, from: entryData).actions, ["Pick a layout"])

        let multiple = ActionChoices(options: ["x", "y"], multiple: true)
        XCTAssertEqual(try decoder.decode(ActionChoices.self, from: encoder.encode(multiple)), multiple)
        XCTAssertEqual(try decoder.decode(ActionChoices.self, from: Data(#"{"options":["x","y"]}"#.utf8)).allowsSeveral, false)
    }
}
