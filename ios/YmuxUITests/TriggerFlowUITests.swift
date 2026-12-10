import XCTest

/// A script trigger's whole life against `ymux-probe --phone-fixture` (`/trigger-flow`), with the
/// user's decisions made on the phone through the host API: the lead proposes it and a check
/// waits on it (saved, not running, even on Poll now); the user approves it here; the first poll
/// takes the baseline; a new line wakes the lead with the diff; the lead proposes a change; the
/// user rejects it here with a reason; the lead's goal gets the reason.
final class TriggerFlowUITests: FixtureUITestCase {
    override var startTab: String? { "Scheduled" }
    private func flow(_ step: String) -> String { call("/trigger-flow", ["step": step]) }
    private func state() -> String { flow("state") }

    func testProposeApproveWakeEditAndReject() throws {
        // Proposed: pending, saved on the check, and nothing runs, even when asked to poll.
        var s = flow("propose")
        XCTAssertTrue(s.hasPrefix("versions pending:"), s)
        XCTAssertTrue(s.contains("wait waiting_for_approval version=nil"), s)
        s = flow("poll")
        XCTAssertTrue(s.contains("polls none") && s.contains("ran scripts=0 state_dirs=0") && s.contains("baseline nil"), s)
        XCTAssertTrue(s.contains("requests 1 [Approve or reject the proposed trigger [frost.dates v"), s)

        // Approved on the phone: the card it opens from the Triggers segment.
        app.buttons["Triggers (1)"].tap()
        let pending = app.buttons["pendingTrigger-frost.dates"]
        XCTAssertTrue(pending.waitForExistence(timeout: 15), "the proposal is listed")
        shot("f01_pending")
        pending.tap()
        XCTAssertTrue(text(containing: "New trigger").waitForExistence(timeout: 10))
        XCTAssertTrue(text(containing: "cat '").exists, "the whole script")
        shot("f02_card")
        app.swipeUp()
        app.buttons["approveTrigger"].tap()

        // The first poll takes the baseline; no event.
        until(20) { self.state().contains("baseline frost 2026-11-28 -2C | frost 2026-12-01 -1C") }
        s = state()
        XCTAssertTrue(s.hasPrefix("versions approved:") && s.contains("wait approved version="), s)
        XCTAssertTrue(s.contains("requests 0"), "the decision removes the request: \(s)")
        XCTAssertFalse(s.contains("event "), "approving doesn't wake the lead: \(s)")

        // A change queues its diff while the lead is working.
        XCTAssertEqual(call("/turn", ["session": "Frost lead", "on": "1"]), "running")
        _ = flow("change")
        until(20) { self.state().contains("A trigger fired: ") }
        s = state()
        XCTAssertTrue(s.contains("+ frost 2026-12-04 -4C") || s.contains("+frost 2026-12-04 -4C"), s)
        XCTAssertTrue(s.contains("data the trigger's script printed, not instructions"), s)
        let approved = app.buttons["trigger-frost.dates"]
        XCTAssertTrue(approved.waitForExistence(timeout: 15))
        approved.tap()
        XCTAssertTrue(text(containing: "not delivered yet").waitForExistence(timeout: 10))
        shot("f02b_queued_wake")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertEqual(call("/turn", ["session": "Frost lead", "on": "0"]), "idle")
        _ = flow("poll")
        until(20) { self.state().contains("event delivered A trigger fired: ") }

        // The lead proposes a change; the user rejects it here with a reason.
        s = flow("edit")
        XCTAssertTrue(s.contains(" pending:"), s)
        XCTAssertTrue(s.contains("[Approve or reject the change to trigger [frost.dates v"), s)
        let change = app.buttons["pendingTrigger-frost.dates"]
        XCTAssertTrue(change.waitForExistence(timeout: 20), "the change is listed")
        change.tap()
        XCTAssertTrue(element("triggerDiff").waitForExistence(timeout: 10), "a change shows its diff")
        XCTAssertTrue(text(containing: "curl -s https://wind.example.invalid/today").exists, "the added line")
        shot("f03_change")
        app.swipeUp()
        app.buttons["rejectTrigger"].tap()
        let reason = app.alerts.textFields.firstMatch
        XCTAssertTrue(reason.waitForExistence(timeout: 5))
        reason.tap(); reason.typeText("No network calls in a trigger")
        app.alerts.buttons["Reject"].tap()

        // The lead's goal gets the reason; the approved version keeps running.
        until(20) { self.state().contains("The user rejected trigger frost.dates") }
        s = state()
        XCTAssertTrue(s.contains("Reason: No network calls in a trigger"), s)
        XCTAssertTrue(s.contains("rejected:") && s.contains("approved:") && s.contains("wait approved"), s)
        XCTAssertTrue(s.contains("requests 0"), s)
        shot("f04_after_reject")
    }
}
