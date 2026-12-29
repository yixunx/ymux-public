import XCTest
@testable import YmuxCore
import YmuxProtocol

@MainActor final class ApplicationContextHistoryTests: XCTestCase {
    private func fixture(_ provider: AgentProvider) throws -> (Coordinator, URL, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-context-resend-" + UUID().uuidString)
        let model = try Coordinator(directory: dir, ymuxVersion: "1.0")
        model.state.settings.projectRoot = dir.path
        var manager = Session(projectID: dir.path, title: "Manager", workspace: dir.path, manager: true)
        manager.threadID = "manager-thread"
        var lead = Session(projectID: dir.path, title: "Lead", workspace: dir.path, manager: true)
        lead.threadID = "lead-thread"; lead.parentID = manager.id
        lead.modelChoice = ModelChoice(provider: provider, model: "fixture", effort: "")
        lead.activity = "Idle"
        var goal = Goal(managerID: lead.id, title: "Context verification")
        goal.projectIDs = [dir.path]
        lead.coordinatorGoalID = goal.id
        model.state.sessions = [manager, lead]
        model.state.goals = [goal]
        model.projects = [Project(name: "Verification", path: dir.path, workspaces: [])]
        model.claudePlugins[lead.id] = dir.appendingPathComponent("binding")
        model.claudePlugins[manager.id] = dir.appendingPathComponent("binding")
        try model.ensureGoalLedger(goal.id)
        return (model, dir, goal.id)
    }

    private func plugin(_ model: Coordinator, _ operation: String, _ fields: Object = [:], index: Int = 1) async throws -> Object {
        let session = model.state.sessions[index]
        let defaults: Object = ["binding": "binding", "threadId": session.threadID]
        return try await model.terminalCLIRequest(session.id, operation: operation, body: defaults.merging(fields) { _, offered in offered })
    }

    private func accepted(_ model: Coordinator, turn: String, receipt: String? = nil, index: Int = 1, offered: Object? = nil) async throws {
        let session = model.state.sessions[index]
        let text = offered.map { string($0["context"]) } ?? model.claudeContext(session)
        var body: Object = ["text": text, "turnId": turn, "receipt": receipt ?? turn]
        if let offeredParts = offered?["contextParts"] {
            body["contextParts"] = offeredParts
        } else if model.observesApplicationContext(session), let data = try? JSONEncoder().encode(model.applicationContextParts(session)) {
            body["contextParts"] = String(decoding: data, as: UTF8.self)
        }
        _ = try await plugin(model, "context", body, index: index)
    }

    @discardableResult private func post(_ model: Coordinator, goalID: String, message: String = "Lead post") throws -> GoalLedgerEntry {
        let goal = try XCTUnwrap(model.state.goals?.first { $0.id == goalID })
        let lead = model.state.sessions[1]
        let result = try model.updateGoal(managerID: lead.id, args: ["goal_id": goalID, "expected_revision": goal.revision, "ledger_message": message])
        return try XCTUnwrap(result.ledgerEntries?.last)
    }

    func testTerminalReceiptsAttachToFirstLeadPostAndCarrySilentTurns() async throws {
        for provider: AgentProvider in [.claude, .pi] {
            let (model, dir, goal) = try fixture(provider)
            defer { model.flushSaves(); try? FileManager.default.removeItem(at: dir) }
            _ = try await plugin(model, "ready")
            _ = try await plugin(model, "event", ["kind": "started", "turnId": "first"])
            if provider == .pi { try await accepted(model, turn: "first") }
            XCTAssertNil(try post(model, goalID: goal).contextResends)
            _ = try await plugin(model, "event", ["kind": "completed", "turnId": "first", "answer": "Done"])

            model.state.sessions[1].handoffContext = "Previous observations"
            let offered = try await plugin(model, "prompt", ["text": "A prompt that will drop"])
            if provider == .pi {
                XCTAssertTrue(string(offered["context"]).contains("Previous observations"))
            } else {
                XCTAssertNil(offered["context"])
            }
            XCTAssertNil(model.state.sessions[1].contextHistory?.pending)
            try await accepted(model, turn: "silent")
            XCTAssertEqual(model.state.sessions[1].contextHistory?.pending?.first?.report.reasons, ["The text changed. ymux couldn’t tell which part changed."])
            _ = model.appendHumanLedgerEntry(goal, action: nil, reply: "Keep going", now: Date())
            XCTAssertNil(model.state.goals?.first?.ledgerEntries?.last?.contextResends)

            _ = try await plugin(model, "event", ["kind": "started", "turnId": "posting"])
            let first = try post(model, goalID: goal, message: "First post in this turn")
            XCTAssertEqual(first.contextResends?.map(\.earlierTurn), [true])
            let second = try post(model, goalID: goal, message: "Second post in this turn")
            XCTAssertNil(second.contextResends)
            // Compaction does not invalidate system-prompt context; a genuine subsequent change attaches cleanly.
            _ = try await plugin(model, "context", ["text": NSNull()])
            XCTAssertNil(model.state.sessions[1].contextHistory?.loss)
            model.state.sessions[1].handoffContext = "Second revision"
            let before = jsonText(try model.goalLedgerPage(goal, managerID: model.state.sessions[1].id))
            let unchanged = model.inboxResult(model.state.sessions[1].id)
            let beforeGoal = jsonText(model.goalInfo(try XCTUnwrap(model.state.goals?.first), details: true))
            try await accepted(model, turn: "posting") // The reply beat the provider acknowledgement.
            try await accepted(model, turn: "posting") // A retransmitted provider receipt is idempotent.
            let entries = try XCTUnwrap(model.state.goals?.first?.ledgerEntries)
            let annotated = try XCTUnwrap(entries.first { $0.id == first.id })
            XCTAssertEqual(annotated.contextResends?.map(\.earlierTurn), [true, false])
            XCTAssertEqual(annotated.contextResends?.last?.reasons, ["The text changed. ymux couldn’t tell which part changed."])
            XCTAssertEqual(annotated.contextResends?.last?.bytes, model.claudeContext(model.state.sessions[1]).utf8.count)
            XCTAssertNil(entries.first { $0.id == second.id }?.contextResends)
            XCTAssertEqual(jsonText(try model.goalLedgerPage(goal, managerID: model.state.sessions[1].id)), before)
            XCTAssertEqual(jsonText(model.inboxResult(model.state.sessions[1].id)), jsonText(unchanged))
            XCTAssertEqual(jsonText(model.goalInfo(try XCTUnwrap(model.state.goals?.first), details: true)), beforeGoal)
            let encoded = try JSONEncoder().encode(HostService.wireEntry(annotated))
            let decoded = try JSONDecoder().decode(HostAPI.Entry.self, from: encoded)
            XCTAssertEqual(HostWorkspaceMapping.ledgerEntry(decoded).contextResends, annotated.contextResends)
            var legacy = object(try JSONSerialization.jsonObject(with: encoded))
            legacy["contextResends"] = nil
            let legacyData = try JSONSerialization.data(withJSONObject: legacy)
            XCTAssertNil(try JSONDecoder().decode(HostAPI.Entry.self, from: legacyData).contextResends)
            if let archive = model.goalLedgerURL(goal) {
                model.flushSaves()
                XCTAssertFalse(try String(contentsOf: archive, encoding: .utf8).contains("ymux couldn’t tell which part changed."))
            }
        }
    }

    func testLegacyTerminalDigestAndCompactionSurviveRestartsWithoutFalseResend() async throws {
        for provider: AgentProvider in [.claude, .pi] {
            let (initial, dir, goal) = try fixture(provider)
            defer { try? FileManager.default.removeItem(at: dir) }

            let digest = Coordinator.contextDigest(initial.claudeContext(initial.state.sessions[1]))
            initial.state.sessions[1].claudeHeldContext = HeldContext(threadID: "lead-thread", digest: digest)
            try initial.persist()
            initial.flushSaves()
            let copy = dir.appendingPathComponent("copy")
            try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
            do {
                let old = try Coordinator(directory: copy)
                old.state = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(initial.state))
                XCTAssertNil(old.state.sessions[1].contextHistory)
                old.projects = initial.projects
                old.claudePlugins[old.state.sessions[1].id] = copy.appendingPathComponent("binding")
                let ready = try await plugin(old, "ready")
                if provider == .pi {
                    XCTAssertEqual(string(ready["appliedContextDigest"]), digest)
                }
                XCTAssertNil(old.state.sessions[1].contextHistory?.pending)
                // Compaction preserves stable system prompt context.
                _ = try await plugin(old, "context", ["text": NSNull()])
                XCTAssertEqual(old.state.sessions[1].claudeHeldContext?.digest, digest)
                old.flushSaves()
            }
            let reloaded = try Coordinator(directory: copy)
            XCTAssertEqual(reloaded.state.sessions.count, 2)
            reloaded.projects = initial.projects
            reloaded.claudePlugins[reloaded.state.sessions[1].id] = copy.appendingPathComponent("binding")
            let resumed = try await plugin(reloaded, "ready")
            if provider == .pi {
                XCTAssertEqual(string(resumed["appliedContextDigest"]), digest)
            }
            XCTAssertNil(reloaded.state.sessions[1].contextHistory?.loss)
            _ = try await plugin(reloaded, "event", ["kind": "started", "threadId": "new-thread", "turnId": "fresh"])
            try await accepted(reloaded, turn: "fresh")
            XCTAssertNil(try post(reloaded, goalID: goal).contextResends)
            reloaded.flushSaves()
        }
    }

    func testGoalManagerLabelsRoutingAndUnexplainedTerminalResends() async throws {
        for provider: AgentProvider in [.claude, .pi] {
            let (model, dir, _) = try fixture(provider)
            defer { model.flushSaves(); try? FileManager.default.removeItem(at: dir) }
            model.state.sessions[0].modelChoice = ModelChoice(provider: provider, model: "fixture", effort: "")
            try await accepted(model, turn: "first", index: 0)
            let manager = model.state.sessions[0], lead = model.state.sessions[1]
            _ = try model.sendMessage(from: lead.id, to: manager.id, text: "Check my goal")
            try model.setGoalRoutingInstructions("Use a separate project for each fixture.")
            try await accepted(model, turn: "changed", index: 0)
            let first = ["id": "changed", "items": [["type": "agentMessage", "text": "Manager response"]]] as Object
            model.recordDiscussionReply(manager.id, turn: first)
            XCTAssertEqual(model.view.managerDiscussion.last?.contextResends?.first?.reasons,
                           ["The routing instructions were edited."])
            try await accepted(model, turn: "identical", index: 0)
            model.recordDiscussionReply(manager.id, turn: ["id": "identical", "items": [["type": "agentMessage", "text": "Another response"]]])
            XCTAssertEqual(model.view.managerDiscussion.last?.contextResends?.first?.reasons, ["ymux couldn’t tell why the context was sent again."])
        }
    }

    func testAnUpdateIsTheOnlyReasonAfterTerminalReconnect() async throws {
        for provider: AgentProvider in [.claude, .pi] {
            let (initial, dir, goal) = try fixture(provider)
            defer { initial.flushSaves(); try? FileManager.default.removeItem(at: dir) }
            let savedPreamble = Coordinator.nodePreamble
            defer { Coordinator.nodePreamble = savedPreamble }
            let choices = ["first", "second"].map {
                ModelCapability(provider: .claude, model: $0, name: $0, efforts: [""], defaultEffort: "", isDefault: false)
            }
            initial.state.settings.modelCatalog = choices
            initial.state.settings.defaultModel = choices[0].choices[0]
            try await accepted(initial, turn: "first")
            let copy = dir.appendingPathComponent("upgrade")
            let upgraded = try Coordinator(directory: copy, ymuxVersion: "2.0")
            defer { upgraded.flushSaves() }
            upgraded.state = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(initial.state))
            upgraded.projects = initial.projects
            upgraded.claudePlugins[upgraded.state.sessions[1].id] = copy.appendingPathComponent("binding")
            let ready = try await plugin(upgraded, "ready")
            if provider == .pi {
                XCTAssertEqual(string(ready["appliedContextDigest"]), Coordinator.contextDigest(initial.claudeContext(initial.state.sessions[1])),
                               "A version number alone does not change the existing held digest")
            } else {
                XCTAssertFalse(upgraded.claudeNeedsSystemPromptRefresh(upgraded.state.sessions[1]),
                               "A version number alone does not change the existing held digest")
            }
            Coordinator.nodePreamble = savedPreamble + " Fixture policy from the newer version."
            upgraded.state.goals?[0].reviewGuides = [ReviewGuide(goalID: goal, worktree: dir.path)]
            upgraded.state.goals?[0].projectIDs = []
            upgraded.state.settings.defaultModel = choices[1].choices[0]
            _ = try await plugin(upgraded, "event", ["kind": "started", "turnId": "changed"])
            try await accepted(upgraded, turn: "changed")
            let changed = try post(upgraded, goalID: goal)
            XCTAssertEqual(changed.contextResends?.first?.reasons, ["ymux was updated (1.0 → 2.0)."])
            _ = try await plugin(upgraded, "event", ["kind": "completed", "turnId": "changed"])
        }
    }

    func testCodexDeveloperInstructionsRefreshOnChangeAndSurviveCompactionAndRollback() async throws {
        let (model, dir, goal) = try fixture(.codex)
        defer { model.client.disconnect(); model.flushSaves(); try? FileManager.default.removeItem(at: dir) }
        let lead = model.state.sessions[1]
        let wire = dir.appendingPathComponent("wire.jsonl")
        let first = try WebSocketFixture()
        defer { withExtendedLifetime(first) {} }
        try await model.client.connect(endpoint: first.endpoint, token: "fixture")
        model.notePolicy(lead, threadID: lead.threadID)
        _ = try await model.providerTurn(lead, text: "First accepted turn", human: true)
        XCTAssertNil(model.state.sessions[1].contextHistory?.pending)
        model.client.onNotification?("thread/compacted", ["threadId": lead.threadID, "turnId": "initial-compaction"])
        XCTAssertTrue(model.threadHoldsPolicy(lead), "Codex developer instructions survive compaction")

        model.client.disconnect()
        let peer = try WebSocketFixture(refusesTurns: 1, payloadLog: wire, turnOutcomesBeforeAcknowledgement: ["", "", ""])
        defer { withExtendedLifetime(peer) {} }
        try await model.client.connect(endpoint: peer.endpoint, token: "fixture")
        let savedPreamble = Coordinator.nodePreamble
        defer { Coordinator.nodePreamble = savedPreamble }
        Coordinator.nodePreamble = savedPreamble + " Fixture policy."
        do {
            _ = try await model.providerTurn(lead, text: "Refused after refresh", human: true)
            XCTFail("Expected refusal")
        } catch {}
        let logged = try String(contentsOf: wire, encoding: .utf8)
        let wireRequests = logged.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? Object }
        XCTAssertFalse(logged.contains("ymux.session-policy."), "Stable instructions must never use per-turn ymux.session-policy")
        XCTAssertTrue(wireRequests.contains { string($0["method"]) == "thread/unsubscribe" })
        XCTAssertTrue(wireRequests.contains { string($0["method"]) == "thread/resume" })
        XCTAssertTrue(logged.contains("Fixture policy."))
        XCTAssertTrue(model.threadHoldsPolicy(model.state.sessions[1]), "Developer instructions refreshed on idle resume before turn")
        _ = try await model.providerTurn(lead, text: "Policy changed", human: true)
        model.state.sessions[1].activeTurn = "fixture-turn-1"
        XCTAssertEqual(try post(model, goalID: goal).contextResends?.first?.reasons, ["The text changed. ymux couldn’t tell which part changed."])
        model.client.onNotification?("thread/compacted", ["threadId": lead.threadID, "turnId": "compact"])
        model.client.onNotification?("item/completed", ["threadId": lead.threadID, "turnId": "compact", "item": ["type": "contextCompaction"]])
        XCTAssertTrue(model.threadHoldsPolicy(model.state.sessions[1]), "Compaction does not invalidate developerInstructions")
        _ = try await model.providerTurn(lead, text: "After compaction", human: true)
        model.state.sessions[1].activeTurn = "fixture-turn-2"
        XCTAssertNil(try post(model, goalID: goal).contextResends, "No resend badge after compaction")
        model.state.sessions[1].activeTurn = nil
        _ = try await model.terminalRequest(lead.id, method: "thread/rollback", params: ["threadId": lead.threadID, "numTurns": 1])
        XCTAssertTrue(model.threadHoldsPolicy(model.state.sessions[1]), "Rollback keeps developerInstructions")
    }

    func testCodexPersistedDeveloperInstructionsAvoidSpuriousResendAcrossYmuxRestart() async throws {
        let (model, dir, goal) = try fixture(.codex)
        defer { model.client.disconnect(); model.flushSaves(); try? FileManager.default.removeItem(at: dir) }
        let lead = model.state.sessions[1]
        let peer = try WebSocketFixture()
        defer { withExtendedLifetime(peer) {} }
        try await model.client.connect(endpoint: peer.endpoint, token: "fixture")
        model.notePolicy(lead, threadID: lead.threadID)
        _ = try await model.providerTurn(lead, text: "First accepted turn", human: true)
        let copy = dir.appendingPathComponent("copy")
        let reopened = try Coordinator(directory: copy)
        defer { reopened.client.disconnect(); reopened.flushSaves() }
        reopened.state = try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(model.state))
        reopened.projects = model.projects
        let wire = dir.appendingPathComponent("wire.jsonl")
        let afterRestart = try WebSocketFixture(threadLifecycle: true, payloadLog: wire)
        defer { withExtendedLifetime(afterRestart) {} }
        try await reopened.client.connect(endpoint: afterRestart.endpoint, token: "fixture")
        _ = try await reopened.terminalRequest(lead.id, method: "thread/resume", params: ["threadId": lead.threadID])
        _ = try await reopened.providerTurn(reopened.state.sessions[1], text: "First turn after restart", human: true)
        reopened.state.sessions[1].activeTurn = "fixture-turn"
        XCTAssertNil(try post(reopened, goalID: goal).contextResends, "Unchanged persisted developerInstructions do not trigger a resend")
        let requests = try String(contentsOf: wire, encoding: .utf8).split(separator: "\n").map {
            object(try JSONSerialization.jsonObject(with: Data($0.utf8)))
        }
        let turnStart = object(requests.first { string($0["method"]) == "turn/start" }?["params"])
        XCTAssertTrue(object(turnStart["additionalContext"]).keys.filter { $0.hasPrefix("ymux.session-policy.") }.isEmpty)
        XCTAssertEqual(requests.filter { string($0["method"]) == "thread/unsubscribe" }.count, 0)
    }
}
