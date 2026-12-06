import XCTest
@testable import YmuxCore

final class QuitPlanTests: XCTestCase {
    func testOnlyCodexWorking() {
        let plan = QuitPlan(working: [.codex, .codex], open: [.codex, .codex], codexConnected: true)
        XCTAssertEqual(plan.question?.title, "2 sessions on this Mac are still working")
        XCTAssertEqual(plan.question?.text, "Keep ymux open, or interrupt them and quit. Conversations remain resumable.")
        XCTAssertEqual(plan.question?.confirm, "Interrupt and quit")
        XCTAssertTrue(plan.interrupt)
    }

    func testOnlyClaudeWorking() {
        let plan = QuitPlan(working: [.claude], open: [.claude], codexConnected: true)
        XCTAssertEqual(plan.question?.title, "1 session on this Mac is still working")
        XCTAssertEqual(plan.question?.text, "Keep ymux open, or interrupt it and quit. Conversations remain resumable.")
        XCTAssertEqual(plan.question?.confirm, "Interrupt and quit")
        XCTAssertTrue(plan.interrupt)
    }

    func testBothWorkingCountsEverySession() {
        let plan = QuitPlan(working: [.codex, .claude, .claude], open: [.codex, .claude, .claude], codexConnected: true)
        XCTAssertEqual(plan.question?.title, "3 sessions on this Mac are still working")
        XCTAssertFalse(plan.question!.title.contains("Codex"))
        XCTAssertEqual(plan.question?.confirm, "Interrupt and quit")
        XCTAssertTrue(plan.interrupt)
    }

    func testCodexDisconnectedWithOnlyClaudeWorkingStillInterrupts() {
        let plan = QuitPlan(working: [.claude], open: [.claude], codexConnected: false)
        XCTAssertEqual(plan.question?.title, "1 session on this Mac is still working")
        XCTAssertFalse(plan.question!.text.contains("Codex"))
        XCTAssertEqual(plan.question?.confirm, "Interrupt and quit")
        XCTAssertTrue(plan.interrupt)
    }

    func testCodexDisconnectedWithOnlyCodexWorking() {
        let plan = QuitPlan(working: [.codex], open: [.codex], codexConnected: false)
        XCTAssertEqual(plan.question?.title, "1 session on this Mac may still be working")
        XCTAssertTrue(plan.question!.text.hasPrefix("Codex is disconnected, so ymux can't interrupt this session or confirm it stops."))
        XCTAssertEqual(plan.question?.confirm, "Quit anyway")
        XCTAssertFalse(plan.interrupt)
    }

    func testCodexDisconnectedWithBothWorkingSaysWhatEachProviderGets() {
        let plan = QuitPlan(working: [.codex, .codex, .claude], open: [.codex, .codex, .claude], codexConnected: false)
        XCTAssertEqual(plan.question?.title, "3 sessions on this Mac may still be working")
        XCTAssertTrue(plan.question!.text.hasPrefix("ymux will interrupt the Claude Code session. Codex is disconnected, so it can't interrupt the 2 Codex sessions or confirm they stop."))
        XCTAssertEqual(plan.question?.confirm, "Interrupt and quit")
        XCTAssertTrue(plan.interrupt)
    }

    /// #328: with remote hosts set up the question says their agents keep running; a session doing a
    /// remote goal's local task is counted, since it stops with this Mac, and named.
    func testRemoteHostsAndLocalTasks() {
        let plain = QuitPlan(working: [.claude, .codex], open: [.claude, .codex], codexConnected: true)
        XCTAssertFalse(plain.question!.text.contains("remote"), "nothing about remote hosts without any")
        let remote = QuitPlan(working: [.claude, .codex], open: [.claude, .codex], codexConnected: true, remoteHosts: true)
        XCTAssertEqual(remote.question?.title, "2 sessions on this Mac are still working")
        XCTAssertEqual(remote.question?.text, "Keep ymux open, or interrupt them and quit. Conversations remain resumable. Goals on remote hosts aren't affected: their agents keep running there.")
        XCTAssertEqual(remote.interrupt, plain.interrupt)
        let one = QuitPlan(working: [.claude], open: [.claude], codexConnected: true, forRemoteGoals: 1, remoteHosts: true)
        XCTAssertEqual(one.question?.title, "1 session on this Mac is still working")
        XCTAssertEqual(one.question?.text, "Keep ymux open, or interrupt it and quit. Conversations remain resumable. It is doing a step that a remote goal asked this Mac for; quitting stops that step too, and its goal waits for the result. Goals on remote hosts aren't affected: their agents keep running there.")
        let all = QuitPlan(working: [.claude, .claude], open: [.claude, .claude], codexConnected: true, forRemoteGoals: 2, remoteHosts: true)
        XCTAssertTrue(all.question!.text.contains(" Both are doing steps that remote goals asked this Mac for; quitting stops them too, and their goals wait for the result."))
        let some = QuitPlan(working: [.claude, .claude, .codex], open: [.claude, .claude, .codex], codexConnected: true, forRemoteGoals: 2, remoteHosts: true)
        XCTAssertTrue(some.question!.text.contains(" 2 of them are doing steps that remote goals asked"))
        // The Codex-disconnected questions say it too.
        let offline = QuitPlan(working: [.codex], open: [.codex], codexConnected: false, forRemoteGoals: 1, remoteHosts: true)
        XCTAssertEqual(offline.question?.title, "1 session on this Mac may still be working")
        XCTAssertTrue(offline.question!.text.hasSuffix("It is doing a step that a remote goal asked this Mac for; quitting stops that step too, and its goal waits for the result. Goals on remote hosts aren't affected: their agents keep running there."))
        // Nothing working here: no question, whatever the remote hosts do.
        XCTAssertNil(QuitPlan(working: [], open: [], codexConnected: true, remoteHosts: true).question)
    }

    func testCodexDisconnectedWithNothingKnownWorkingQuitsWithoutAsking() {
        XCTAssertEqual(QuitPlan(working: [], open: [], codexConnected: false), QuitPlan(working: [], open: [], codexConnected: true))
        let idle = QuitPlan(working: [], open: [], codexConnected: false)
        XCTAssertNil(idle.question); XCTAssertFalse(idle.interrupt)
        // A Codex turn only waiting for messages can't be interrupted while disconnected; a Claude one can.
        XCTAssertFalse(QuitPlan(working: [], open: [.codex], codexConnected: false).interrupt)
        XCTAssertTrue(QuitPlan(working: [], open: [.claude], codexConnected: false).interrupt)
        XCTAssertTrue(QuitPlan(working: [], open: [.codex], codexConnected: true).interrupt)
    }

    @MainActor func testDisconnectedQuitCanSkipCodexItAlreadyWarnedAbout() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var session = Session(projectID: "fixture", title: "Offline worker", workspace: dir.path)
        session.threadID = "saved-thread"; session.activeTurn = "saved-turn"; c.state.sessions = [session]
        XCTAssertEqual(c.quitPlan.question?.confirm, "Quit anyway")
        XCTAssertFalse(c.quitPlan.interrupt)
        try await c.interruptForQuit(skippingDisconnectedCodex: true)
        XCTAssertEqual(c.state.sessions[0].activeTurn, "saved-turn")
    }
}
