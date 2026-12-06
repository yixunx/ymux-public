import XCTest
@testable import YmuxCore

final class SnapshotInvariantTests: XCTestCase {
    func testConsistentWorkspaceHasNoViolations() {
        var state = Snapshot()
        var parent = Goal(managerID: "", title: "Parent"), child = Goal(managerID: "", title: "Child")
        child.parentGoalID = parent.id
        parent.ledgerEntries = [GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "a")]
        var worker = Session(projectID: "/p", title: "W", workspace: "/p"); worker.goalID = child.id
        state.goals = [parent, child]; state.sessions = [worker]; state.goalOrder = [parent.id, child.id]
        state.goalPinnedSessionIDs = [child.id: worker.id]
        XCTAssertEqual(state.violations(), [])
    }

    func testEachBrokenLinkAndDuplicateIsReported() {
        var state = Snapshot()
        var a = Goal(managerID: "", title: "A"), b = Goal(managerID: "", title: "B")
        a.parentGoalID = b.id; b.parentGoalID = a.id
        let entry = GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "x")
        a.ledgerEntries = [entry, entry]
        var orphan = Goal(managerID: "", title: "Orphan"); orphan.parentGoalID = "gone"
        var session = Session(projectID: "/p", title: "S", workspace: "/p"); session.goalID = "gone"; session.coordinatorGoalID = "gone-too"
        state.goals = [a, b, orphan, orphan]; state.sessions = [session, session]
        state.goalOrder = [a.id, a.id]; state.goalPinnedSessionIDs = [a.id: "no-session"]
        let found = state.violations()
        for expected in ["duplicate session \(session.id)", "duplicate goal \(orphan.id)", "duplicate goal order entry \(a.id)",
                         "duplicate discussion entry in goal \(a.id) \(entry.id)", "goal \(orphan.id) has missing parent gone",
                         "goal \(a.id) is its own ancestor", "goal \(b.id) is its own ancestor",
                         "session \(session.id) has missing goal gone", "session \(session.id) has missing lead goal gone-too",
                         "pinned session no-session for goal \(a.id) is missing"] {
            XCTAssertTrue(found.contains(expected), expected + " in " + found.joined(separator: "\n"))
        }
    }
}
