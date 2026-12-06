import XCTest
@testable import YmuxCore

/// A Claude CLI that exits at startup is reported promptly with its own output,
/// leaves no placeholder behind, and a disconnected worker can be re-dispatched (#125).
final class ClaudeLaunchFailureTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL, Session) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-claude-launch-" + UUID().uuidString)
        let c = try Coordinator(directory: root)
        c.state.settings.claudeExecutable = "/usr/bin/true"
        c.state.settings.modelCatalog = ModelCapability.claude([["value": "a1", "supportedEffortLevels": ["low"]]])
        c.projects = [Project(name: "Fixture", path: root.resolvingSymlinksInPath().path, workspaces: [])]
        var lead = Session(projectID: c.projects[0].path, title: "Lead", workspace: c.projects[0].path, manager: true)
        lead.modelChoice = ModelChoice(provider: .claude, model: "a1", effort: "low")
        lead.threadID = "lead-thread"; lead.activity = "Idle"
        c.state.sessions = [lead]
        // A test plugin: sessions titled "Broken" exit before connecting; others connect.
        c.fakeTerminals.onLaunch = { [weak c] s in
            guard let c else { return }
            c.claudePlugins[s.id] = root.appendingPathComponent("binding")
            if s.title.hasPrefix("Broken") {
                Task { @MainActor in c.claudeTerminalExited(s.id, exited: (1, "Last login: Fri Oct 23 on ttys016\nError: EPERM: operation not permitted, open 'CLAUDE.md'\n\n")) }
            } else {
                Task { @MainActor in _ = try? await c.claudeRequest(s.id, operation: "ready", body: ["binding": "binding", "threadId": s.threadID]) }
            }
        }
        return (c, root, lead)
    }
    /// Acknowledges the next prompt queued for `id` as the plugin would.
    @MainActor private func acknowledgePrompt(_ c: Coordinator, _ id: String, turn: String) {
        Task { @MainActor in
            for _ in 0..<200 {
                if let command = c.claudeCommands[id]?.first {
                    _ = try await c.claudeRequest(id, operation: "ack", body: ["binding": "binding", "id": string(command["id"]), "result": ["turn": ["id": turn]]])
                    return
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }

    @MainActor func testConnectionTimeoutNamesGoalManagerAndQuickChat() async throws {
        let (c, root, lead) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.fakeTerminals.onLaunch = { _ in } // A live CLI stalled before its plugin sends ready.
        for title in ["Goal manager", "Quick chat · Fixture"] {
            c.state.sessions[0].title = title
            do {
                try await c.ensureClaude(lead.id, timeout: 0.01)
                XCTFail("A disconnected session must time out")
            } catch let error as ClaudeNotConnected {
                XCTAssertTrue(error.message.contains(title), error.message)
                // Login or trust only when its terminal shows that dialog (#405).
                XCTAssertTrue(error.message.contains("/exit in its terminal"), error.message)
                XCTAssertFalse(error.message.contains("login") || error.message.contains("trust"), error.message)
                XCTAssertFalse(error.exited)
            }
        }
    }

    @MainActor func testWorkerThatExitsAtStartupFailsFastWithItsOutputAndIsArchived() async throws {
        let (c, root, lead) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let started = Date()
        let response = await c.executeTool(id: 1, params: ["threadId": lead.threadID, "callId": "start-1", "tool": "ymux_start_worker", "arguments": [
            "project_id": c.projects[0].path, "workspace": c.projects[0].path, "title": "Broken worker", "instruction": "Reply OK",
            "provider": "claude", "model": "a1", "effort": "low"]])
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "The exit is reported without waiting for the connection timeout")
        XCTAssertEqual(response["success"] as? Bool, false)
        let text = string((response["contentItems"] as? [Object])?.first?["text"])
        XCTAssertTrue(text.contains("exited before connecting"), text)
        XCTAssertTrue(text.contains("exit status 1"), text)
        XCTAssertTrue(text.contains("EPERM: operation not permitted"), text)
        XCTAssertTrue(text.contains("archived the new session"), text)
        XCTAssertFalse(text.contains("Last login"), text)
        XCTAssertFalse(Coordinator.claudeLaunchFailure(status: 0, output: "").contains("exit status"), "A zero status from the login shell is not reported")
        let worker = try XCTUnwrap(c.state.sessions.first { $0.title == "Broken worker" })
        XCTAssertTrue(worker.archived)
        XCTAssertEqual(worker.intent, "", "An undelivered instruction is not recorded as intent")
        XCTAssertTrue(worker.lastOutcome.contains("EPERM"), worker.lastOutcome)
        XCTAssertFalse(c.state.receipts.contains { $0.sessionID == worker.id && $0.state == "Outcome unknown" })
    }

    @MainActor func testManagerDispatchReconnectsDisconnectedClaudeWorker() async throws {
        let (c, root, lead) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var worker = Session(projectID: c.projects[0].path, title: "Worker", workspace: c.projects[0].path)
        worker.modelChoice = lead.modelChoice; worker.threadID = "worker-thread"; worker.parentID = lead.id
        worker.activeTurn = "lost-turn"
        c.state.sessions.append(worker)
        // A usage-limit outage ended the turn and closed the terminal.
        c.claudeTerminalExited(worker.id)
        XCTAssertEqual(c.state.sessions[1].activity, "Unknown")
        acknowledgePrompt(c, worker.id, turn: "next-turn")
        try await c.send(worker.id, text: "Resume your work", caller: "manager:" + lead.id, expectedRevision: c.state.sessions[1].revision)
        XCTAssertEqual(c.state.sessions[1].activeTurn, "next-turn")
        XCTAssertEqual(c.state.sessions[1].activity, "Running")
        XCTAssertEqual(c.state.sessions[1].intent, "Resume your work")
    }

    @MainActor func testUndeliveredInstructionKeepsPreviousIntentAndRevision() async throws {
        let (c, root, lead) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        var worker = Session(projectID: c.projects[0].path, title: "Broken old worker", workspace: c.projects[0].path)
        worker.modelChoice = lead.modelChoice; worker.threadID = "worker-thread"; worker.parentID = lead.id
        worker.intent = "Earlier task"; worker.revision = 4; worker.activity = "Idle"
        c.state.sessions.append(worker)
        do {
            try await c.send(worker.id, text: "New task", caller: "manager:" + lead.id, expectedRevision: 4)
            XCTFail("The launch failure is reported")
        } catch { XCTAssertTrue(error.localizedDescription.contains("EPERM"), error.localizedDescription) }
        XCTAssertEqual(c.state.sessions[1].intent, "Earlier task")
        XCTAssertEqual(c.state.sessions[1].revision, 4)
        XCTAssertFalse(c.state.sessions[1].archived, "Only a session that never connected is archived by start_worker")
    }

    @MainActor func testToolResultIsHeldUntilTheToolFinishes() async throws {
        let (c, root, lead) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        c.claudePlugins[lead.id] = root.appendingPathComponent("binding")
        let key = "claude:\(lead.threadID):call-1"
        c.claudeToolTasks.insert(key); c.state.toolResults[key] = "pending"
        Task { @MainActor in
            try await Task.sleep(nanoseconds: 300_000_000)
            c.state.toolResults[key] = jsonText(["success": true, "contentItems": [["type": "inputText", "text": "done"]]] as Object)
            c.claudeToolTasks.remove(key)
        }
        let started = Date()
        let held = try await c.claudeRequest(lead.id, operation: "result", body: ["binding": "binding", "id": "call-1"])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.25, "The request waits instead of making the plugin sleep")
        XCTAssertEqual(object(held["result"])["success"] as? Bool, true)

        c.claudeResultWait = 0.2
        let running = "claude:\(lead.threadID):call-2"
        c.claudeToolTasks.insert(running); c.state.toolResults[running] = "pending"
        let timedOut = try await c.claudeRequest(lead.id, operation: "result", body: ["binding": "binding", "id": "call-2"])
        XCTAssertNil(timedOut["result"], "A still-running tool returns no result and the plugin asks again")

        c.claudeToolTasks.remove(running)
        let lost = try await c.claudeRequest(lead.id, operation: "result", body: ["binding": "binding", "id": "call-2"])
        XCTAssertEqual(object(lost["result"])["success"] as? Bool, false, "A call no longer running reports an unknown outcome instead of waiting forever")
    }
}
