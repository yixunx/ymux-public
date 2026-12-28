import XCTest
import YmuxProtocol
@testable import ymux

/// #396: how the goal page lists its agents and says what sending to one does.
final class AgentsTests: XCTestCase {
    private func agent(_ title: String, lead: Bool = false, phase: String = "idle", provider: String = "claude", hibernated: Bool? = nil) -> HostAPI.AgentStatus {
        HostAPI.AgentStatus(id: title, title: title, role: lead ? "Lead" : "Worker", isLead: lead, provider: provider, phase: phase, phaseTitle: phase, hibernated: hibernated)
    }

    func testTheLeadComesFirstThenWhoNeedsYouThenWhoWorks() {
        let list = [agent("idle"), agent("busy", phase: "running"), agent("lead", lead: true), agent("ask", phase: "needsYou"), agent("busy2", phase: "running")]
        XCTAssertEqual(AgentList.ordered(list).map(\.title), ["lead", "ask", "busy", "busy2", "idle"])
    }

    func testTheSummarySaysWhatTheyDo() {
        XCTAssertEqual(AgentList.summary([agent("lead", lead: true, phase: "running"), agent("a", phase: "running"), agent("b"), agent("c", phase: "needsYou")]),
                       "Lead working · 1 of 3 workers working · 1 needs you")
        XCTAssertEqual(AgentList.summary([agent("lead", lead: true, hibernated: true)]), "Lead hibernated")
        XCTAssertEqual(AgentList.summary([agent("a")]), "1 worker")
    }

    func testWhatSendingDoesDependsOnTheAgentsCLI() {
        let agy = agent("a", phase: "running", provider: "agy")
        XCTAssertEqual(AgentList.provider(agy), "Antigravity")
        XCTAssertTrue(AgentList.note(agy)!.contains("next model call"))
        XCTAssertNil(AgentList.note(agent("idle")))
        XCTAssertTrue(AgentList.note(agent("c", phase: "running"))!.contains("Claude Code holds"))
        XCTAssertTrue(AgentList.note(agent("x", phase: "running", provider: "codex"))!.contains("joins its current turn"))
        XCTAssertTrue(AgentList.note(agent("p", phase: "running", provider: "pi"))!.contains("joins its current turn"))
        XCTAssertTrue(AgentList.note(agent("h", hibernated: true))!.contains("resumes it first"))
        XCTAssertEqual(AgentList.provider(agent("u", provider: "new")), "Agent")
    }

    func testTheResultSaysWhatHappened() {
        XCTAssertEqual(AgentPromptResult.outcome("started").text, "Sent. Its turn started.")
        XCTAssertEqual(AgentPromptResult.outcome("queued").text, "Sent. Claude Code starts it when the current turn ends.")
        XCTAssertEqual(AgentPromptResult.outcome("steered").text, "Sent into its current turn.")
        XCTAssertEqual(AgentPromptResult.failed("It's archived.").text, "Not sent: It's archived.")
        XCTAssertTrue(AgentPromptResult.noAnswer.text.contains("won't type it twice"))
    }
}
