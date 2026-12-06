import XCTest
import YmuxProtocol
@testable import ymux

/// #296: posts are named as the Mac names them, and set apart as the Mac sets them.
final class EntrySeparationTests: XCTestCase {
    private func entry(_ author: String, _ authorID: String, kind: String = "message") -> HostAPI.Entry {
        HostAPI.Entry(id: UUID().uuidString, author: author, authorID: authorID, kind: kind, markdown: "Text", actions: [], createdAt: Date(), revision: 1)
    }

    func testALeadsPostsReadLeadAgentAsOnTheMac() {
        // The current lead, by its session.
        XCTAssertEqual(EntrySeparation.name(entry("Goal · Reach the Mac", "lead-2"), leadID: "lead-2"), "Lead agent")
        // An earlier lead of the goal, by its conversation's title.
        XCTAssertEqual(EntrySeparation.name(entry("Goal · Reach the Mac", "lead-1"), leadID: "lead-2"), "Lead agent")
        // Before the goal's summary has loaded.
        XCTAssertEqual(EntrySeparation.name(entry("Goal · Reach the Mac", "lead-1"), leadID: nil), "Lead agent")
        XCTAssertEqual(EntrySeparation.name(entry("Garden planner", "manager"), leadID: "lead-2"), "Garden planner")
        XCTAssertEqual(EntrySeparation.name(entry("You", "human", kind: "reply"), leadID: "lead-2"), "You")
        XCTAssertEqual(EntrySeparation.name(entry("ymux", "ymux", kind: "status"), leadID: "lead-2"), "ymux")
        XCTAssertEqual(EntrySeparation.name(entry("Goal", "goal", kind: "description"), leadID: "lead-2"), "Goal")
        // The Manager tab names every agent post after the goal manager.
        XCTAssertEqual(EntrySeparation.name(entry("Front desk", "manager"), leadID: nil, agentName: "Goal manager"), "Goal manager")
        XCTAssertEqual(EntrySeparation.name(entry("You", "human", kind: "reply"), leadID: nil, agentName: "Goal manager"), "You")
        XCTAssertEqual(EntrySeparation.initial("Lead agent"), "L")
        XCTAssertEqual(EntrySeparation.initial("You"), "Y")
    }

    /// #297: a change of turn (you and an agent) is set apart more strongly than one agent's
    /// post after another's. #300: between agents' posts there's one rule, as wide as the text,
    /// whether the same author carries on or another agent writes.
    func testBoundariesAreRankedAsAConversationIs() {
        let lead = entry("Goal · A", "lead"), earlierLead = entry("Goal · A", "lead-1"), worker = entry("Worker", "worker")
        let you = entry("You", "human", kind: "reply")
        let event = entry("ymux", "ymux", kind: "status"), alert = entry("ymux", "ymux", kind: "alert")
        let description = entry("Goal", "goal", kind: "description")
        let manager = entry("Front desk", "manager"), managerUpdate = entry("Front desk", "manager", kind: "update")
        typealias B = EntrySeparation.Boundary
        let boundary = EntrySeparation.boundary

        // The lead carrying on, an earlier lead and the current one, and ymux's quiet lines among
        // them: the same text-wide rule as another agent's post, no longer inset to the name (#300).
        XCTAssertEqual(boundary(lead, lead), .rule)
        XCTAssertEqual(boundary(earlierLead, lead), .rule)
        XCTAssertEqual(boundary(lead, event), .rule)
        XCTAssertEqual(boundary(event, lead), .rule)
        XCTAssertEqual(boundary(lead, worker), .rule)
        XCTAssertEqual(boundary(worker, lead), .rule)
        // Two of ymux's lines run together.
        XCTAssertEqual(boundary(event, alert), .none)
        // A change of turn: space around your band, on both sides.
        XCTAssertEqual(boundary(lead, you), .turn)
        XCTAssertEqual(boundary(you, lead), .turn)
        XCTAssertEqual(boundary(event, you), .turn)
        XCTAssertEqual(boundary(you, event), .turn)
        // Two of your posts: the same rule, inside the band.
        XCTAssertEqual(boundary(you, you), B.betweenYourPosts)
        // The description's card has edges of its own.
        XCTAssertEqual(boundary(description, lead), .none)
        XCTAssertEqual(boundary(description, you), .none)

        // The Manager tab's posts are separated alike.
        XCTAssertEqual(boundary(manager, managerUpdate), .rule)
        XCTAssertEqual(boundary(manager, you), .turn)

        XCTAssertTrue(EntrySeparation.isSystemLine(alert))
        XCTAssertFalse(EntrySeparation.isSystemLine(entry("ymux", "ymux", kind: "message")))
    }
}
