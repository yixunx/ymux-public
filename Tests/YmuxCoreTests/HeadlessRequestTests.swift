import XCTest
import YmuxProtocol
@testable import YmuxCore

/// What agents without a terminal ask with cards of their own: dialogs of Pi's extensions and Claude Code's folder trust.
final class HeadlessRequestTests: XCTestCase {
    private func card(_ params: Object) throws -> AgentRequestCard {
        try XCTUnwrap(Attention(id: "pi:s:d", wireID: "d", method: Attention.piDialog, params: params, sessionID: "s", generation: 0).card)
    }
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-headless-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// A switch while a start is on its way: the program runs once, in the mode the agent has by then.
    @MainActor func testASwitchDuringAStart() async throws {
        let c = try Coordinator(directory: folder()), fake = FakeTerminals(); c.terminals = fake
        defer { c.terminals?.stopAll() }
        let runs = try XCTUnwrap(c.terminals as? AgentRuns), before = Session(projectID: "p", title: "Pi", workspace: "/tmp", manager: false)
        c.state.sessions = [before]; c.state.sessions[0].modelChoice = ModelChoice(provider: .pi, model: "a/b", effort: "low")
        let id = before.id, plan = LaunchPlan(arguments: ["/bin/cat"], workingDirectory: "/tmp", environment: [:])
        var terminals = 0; fake.onLaunch = { _ in terminals += 1 }
        // Switched to the panel after the caller looked.
        c.state.sessions[0].headless = true
        try await runs.launch(before) { plan }
        XCTAssertEqual(terminals, 0); XCTAssertNotNil(runs.headless[id]); runs.stop(id)
        // Switched to its terminal while the plan was made.
        do {
            try await runs.launch(before) { XCTAssertTrue(runs.isRunning(id)); runs.hangUp(id); c.state.sessions[0].headless = nil; return plan }
            XCTFail("It was stopped")
        } catch {}
        XCTAssertNil(runs.headless[id]); XCTAssertFalse(runs.isRunning(id))
        try await runs.launch(before) { plan }; XCTAssertEqual(terminals, 1)
    }

    func testPiDialogsBecomeCards() throws {
        let confirm = try card(["method": "confirm", "title": "Clear session?", "message": "All messages will be lost."])
        XCTAssertEqual(confirm.title, "Clear session?"); XCTAssertEqual(confirm.detail, "All messages will be lost."); XCTAssertEqual(confirm.options.map(\.id), ["yes", "no"])
        let select = try card(["method": "select", "title": "Which wood?", "options": ["Larch", "Spruce"]])
        XCTAssertEqual(select.questions.first?.choices.map(\.label), ["Larch", "Spruce"]); XCTAssertEqual(select.questions.first?.onlyChoices, true)
        let input = try card(["method": "input", "title": "How many?", "placeholder": "A number"])
        XCTAssertEqual(input.questions.first?.placeholder, "A number"); XCTAssertEqual(input.questions.first?.onlyChoices, false)
        XCTAssertEqual(try card(["method": "editor", "title": "Plan", "prefill": "a\nb"]).questions.first?.prefill, "a\nb")
        for shown in [select, input] { XCTAssertEqual(shown.options.map(\.id), [AgentRequestCard.dismiss]) }
        XCTAssertNil(Attention(id: "a", wireID: "d", method: Attention.piDialog, params: ["method": "setWidget"], sessionID: "s", generation: 0).card)
    }
    func testPiGetsTheAnswerItAskedFor() throws {
        let select: Object = ["method": "select", "options": ["Larch", "Spruce"]]
        func reply(_ response: Object, _ params: Object = [:]) throws -> String { jsonText(try AgentRequestCard.piResponse(response, to: params)) }
        XCTAssertEqual(try reply(["decision": "yes"]), #"{"confirmed":true}"#); XCTAssertEqual(try reply(["decision": "no"]), #"{"confirmed":false}"#)
        XCTAssertEqual(try reply(["decision": "dismiss"], select), #"{"cancelled":true}"#)
        // As a card sends it.
        let answers = try XCTUnwrap(card(["method": "select", "title": "Which?", "options": ["Larch", "Spruce"]]).response(answers: ["answer": ["Larch"]]))
        XCTAssertEqual(try reply(answers, select), #"{"value":"Larch"}"#)
        XCTAssertThrowsError(try reply(["answers": ["answer": ["answers": ["Oak"]]]], select), "Only what Pi listed")
        XCTAssertThrowsError(try reply([:], select)); XCTAssertThrowsError(try reply(["decision": "allow_similar"]))
    }
    @MainActor func testAPhoneGetsWhatTheFieldsNeed() throws {
        let request = Attention(id: "pi:s:d", wireID: "d", method: Attention.piDialog, params: ["method": "editor", "title": "Plan", "prefill": "a", "placeholder": "b"], sessionID: "s", generation: 0)
        let wire = HostService.wire(try XCTUnwrap(request.card), request: request, agentName: "Pi", workspace: "/w")
        XCTAssertEqual(wire.questions?.first?.prefill, "a"); XCTAssertEqual(wire.questions?.first?.placeholder, "b"); XCTAssertNil(wire.questions?.first?.onlyChoices)
        let old = #"{"id":"q","text":"t","choices":[],"multiple":false,"secret":false}"#
        XCTAssertNil(try JSONDecoder().decode(HostAPI.PendingApproval.Question.self, from: Data(old.utf8)).prefill)
    }

    func testClaudeSaysWhichFolderItDoesNotTrust() throws {
        let said = "Some warning\nIgnoring 2 permissions.allow entries from .claude/settings.json: this workspace has not been trusted. Run Claude Code interactively here once and accept the trust dialog, or set projects[\"/work/a \\\"b\\\"\"].hasTrustDialogAccepted: true in /Users/me/.claude.json.\n"
        let trust = try XCTUnwrap(ClaudeFolderTrust(said))
        XCTAssertEqual(trust.folder, "/work/a \"b\""); XCTAssertEqual(trust.file.path, "/Users/me/.claude.json")
        XCTAssertNil(ClaudeFolderTrust("projects[\"/work\"].hasTrustDialogAccepted: true in /Users/me/.claude.json"))
        XCTAssertNil(ClaudeFolderTrust(String(said.prefix(120))), "Its text can arrive in parts")
        let request = Attention(id: "t", wireID: "trust", method: Attention.folderTrust, params: trust.params, sessionID: "s", generation: 0)
        XCTAssertEqual(request.card?.options.map(\.id), ["trust", "continue"]); XCTAssertFalse(request.holdsAgent, "The agent goes on without it")
    }
    func testTrustKeepsTheRestAndWaitsForClaudesLock() throws {
        let home = try folder(), file = home.appendingPathComponent(".claude.json"), lock = file.path + ".lock"
        try #"{"cost":0.1,"big":1767061829123456789,"projects":{"/a":{"history":[1]},"/b":{}}}"#.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { try? FileManager.default.removeItem(atPath: lock) }
        let start = Date(); try FolderTrust.trustForClaude("/a", file: file)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.3); XCTAssertFalse(FileManager.default.fileExists(atPath: lock))
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object), projects = object(saved["projects"])
        XCTAssertEqual(object(projects["/a"])["hasTrustDialogAccepted"] as? Bool, true); XCTAssertEqual(object(projects["/a"])["history"] as? [Int], [1]); XCTAssertNotNil(projects["/b"])
        XCTAssertEqual(saved["cost"] as? Double, 0.1); XCTAssertEqual(saved["big"] as? Int, 1767061829123456789)
        // Held on by a running one: nothing is written over its change.
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        XCTAssertThrowsError(try FolderTrust.trustForClaude("/b", file: file))
        // Left behind by one that ended.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: lock)
        XCTAssertNoThrow(try FolderTrust.trustForClaude("/b", file: file))
    }
    @MainActor func testATurnsEndLeavesThemToTheirProcess() throws {
        let c = try Coordinator(directory: folder())
        c.attention = [Attention.piDialog, Attention.folderTrust, "claude/requestApproval"].map { Attention(id: $0, wireID: $0, method: $0, params: [:], sessionID: "s", generation: 0) }
        c.endClaudeTurnRequests("s"); XCTAssertEqual(c.attention.map(\.method), [Attention.piDialog, Attention.folderTrust])
        c.forgetClaudeDialogs("s"); XCTAssertEqual(c.attention.count, 2)
        c.closeHeadlessRequest(Attention.folderTrust, session: "s"); XCTAssertTrue(c.isHeldUp("s"), "Pi still waits")
    }
}
