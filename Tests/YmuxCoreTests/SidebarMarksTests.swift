import XCTest
@testable import YmuxCore

/// The columns of the marks at a sidebar row's right edge (#312): one status column shared by the
/// count, the dot and a lone clock, a warning column only on rows with a warning, and nothing
/// reserved for marks a row doesn't show.
final class SidebarMarksTests: XCTestCase {
    private func row(_ phase: GoalPhase, count: Int = 0, unread: Bool = false, warning: String? = nil, problem: String? = nil,
                     background: Bool = false) -> GoalSummary {
        GoalSummary(id: UUID().uuidString, title: "t", detail: "", parentID: nil, status: "active", viewStatus: "", phase: phase,
                    needsYouCount: count, needsYouShade: 0, waitingSince: nil, running: false, attentionNote: warning,
                    icon: ProjectIcon.choices[0], projectIDs: [], nextCheck: nil, finishedAt: Date(), hasLead: true,
                    automaticOwner: false, reviewSending: false, hasCatalogProject: false, unseenUpdate: unread, grouped: false,
                    background: background, busy: false, backgroundProblem: problem, closedInBackground: false, move: nil)
    }

    func testEachStatusMarkTakesTheEdgeColumn() {
        XCTAssertEqual(row(.needsYou, count: 3).sidebarMarks, SidebarMarks(status: .count, warning: nil, clockBeside: false))
        XCTAssertEqual(row(.idle, unread: true).sidebarMarks, SidebarMarks(status: .dot, warning: nil, clockBeside: false))
        XCTAssertEqual(row(.working, unread: true).sidebarMarks.status, .dot)
        // A clock that's a row's only mark is where counts and dots are, not left of them.
        let clock = row(.waiting).sidebarMarks
        XCTAssertEqual(clock, SidebarMarks(status: .clock, warning: nil, clockBeside: false))
        XCTAssertEqual(clock.clockColumn, 0)
        XCTAssertEqual(clock.columns, 1)
        XCTAssertEqual(row(.idle).sidebarMarks.columns, 0)
    }

    func testACountHidesTheDotAndTheWarning() {
        let marks = row(.needsYou, count: 2, unread: true, warning: "stuck").sidebarMarks
        XCTAssertEqual(marks, SidebarMarks(status: .count, warning: nil, clockBeside: false))
        XCTAssertEqual(marks.columns, 1)
    }

    func testAClockWithADotStaysBesideIt() {
        let marks = row(.waiting, unread: true).sidebarMarks
        XCTAssertEqual(marks, SidebarMarks(status: .dot, warning: nil, clockBeside: true))
        XCTAssertEqual(marks.clockColumn, 1)
        XCTAssertEqual(marks.columns, 2)
        // With a warning, the warning keeps its column and the clock goes left of it.
        let warned = row(.waiting, unread: true, warning: "stuck").sidebarMarks
        XCTAssertEqual(warned.warningColumn, 1)
        XCTAssertEqual(warned.clockColumn, 2)
        XCTAssertEqual(warned.columns, 3)
    }

    func testWarningsLineUpAndKeepTheStatusColumn() {
        // An Idle-like section with warnings: every warning is in column 1, whatever else the row shows.
        let section = [row(.idle, warning: "a"), row(.idle, unread: true, warning: "b"), row(.waiting, warning: "c"),
                       row(.idle, problem: "d", background: true), row(.idle, unread: true), row(.idle)]
        let marks = section.map(\.sidebarMarks)
        XCTAssertEqual(marks.map(\.warningColumn), [1, 1, 1, 1, nil, nil])
        XCTAssertEqual(marks.map(\.status), [.none, .dot, .clock, .none, .dot, .none])
        // A warning-only row keeps the status column free so its warning lines up with the others.
        XCTAssertEqual(marks.map(\.columns), [2, 2, 2, 2, 1, 0])
        // A background goal's problem is the warning's text when it has one.
        XCTAssertEqual(row(.idle, warning: "note", problem: "problem", background: true).sidebarMarks.warning, "problem")
    }

    func testASectionWithoutWarningsReservesOnlyWhatItsRowsShow() {
        // As in v0.204.0: a count, a dot or a clock takes one column, a clock and a dot two, nothing none.
        let section = [row(.needsYou, count: 1), row(.needsYou, count: 12), row(.idle, unread: true), row(.waiting),
                       row(.waiting, unread: true), row(.working), row(.idle)]
        XCTAssertEqual(section.map(\.sidebarMarks.columns), [1, 1, 1, 1, 2, 0, 0])
        XCTAssertTrue(section.allSatisfy { $0.sidebarMarks.warningColumn == nil })
    }

    func testAQuietBackgroundGoalShowsOnlyItsClock() {
        // In Background a goal's unread posts don't show a dot (#279), so its clock is its only mark.
        let marks = row(.waiting, unread: true, background: true).sidebarMarks
        XCTAssertEqual(marks, SidebarMarks(status: .clock, warning: nil, clockBeside: false))
    }
}
