import XCTest
@testable import YmuxCore

@MainActor final class PiContinuationTests: XCTestCase {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("pi-continuation-" + UUID().uuidString) }
    private let pi = ModelChoice(provider: .pi, model: "moonshotai/kimi-k2.6", effort: "off")
    private let codex = ModelChoice(provider: .codex, model: "gpt-6-luna", effort: "high")
    private let claude = ModelChoice(provider: .claude, model: "claude-haiku-5-5", effort: "high")
    private func bind(_ c: Coordinator, _ s: Session) {
        c.claudePlugins[s.id] = c.directory.appendingPathComponent("binding")
        c.claudeReady.insert(s.id); c.claudeHeartbeats[s.id] = Date()
    }
    private func request(_ c: Coordinator, _ id: String, _ op: String, _ fields: Object = [:]) async throws -> Object {
        var body = fields; body["binding"] = c.claudePlugins[id]?.lastPathComponent ?? "binding"
        if body["threadId"] == nil { body["threadId"] = c.state.sessions.first { $0.id == id }?.threadID ?? "" }
        return try await c.terminalCLIRequest(id, operation: op, body: body)
    }
    private func command(_ c: Coordinator, _ id: String) async throws -> Object {
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            let value = try await request(c, id, "poll")
            if let command = value["command"] as? Object { return command }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw YmuxError.message("No command in fixture")
    }
    private func ack(_ c: Coordinator, _ id: String, _ cmd: Object, _ result: Object) async throws {
        _ = try await request(c, id, "ack", ["id": string(cmd["id"]), "result": result])
    }
    private func checkpoint(_ c: Coordinator, _ s: Session, piEntries: Bool) async throws -> Object {
        let start = try await request(c, s.id, "checkpoint-start")
        var value: Object = ["threadId": s.threadID]
        if piEntries { value["entries"] = [["type": "message", "message": ["role": "user", "content": "Pi visible checkpoint"]]] }
        else { value["messages"] = [["role": "user", "content": "Claude visible checkpoint"]] }
        _ = try await request(c, s.id, "checkpoint-chunk", ["uploadId": string(start["uploadId"]), "index": 0, "text": jsonText(value)])
        return try await request(c, s.id, "checkpoint-finish", ["uploadId": string(start["uploadId"]), "count": 1])
    }
    private func owner(_ c: Coordinator, project: String) -> (Session, Goal) {
        var s = Session(projectID: project, title: "Pi lead", workspace: project, manager: true)
        s.modelChoice = pi; s.threadID = "pi-owner"; s.coordinatorGeneration = 1
        var g = Goal(managerID: s.id, title: "Pi goal"); g.projectIDs = [project]; g.automaticOwner = true; g.coordinatorGeneration = 1; g.workState = "agent"
        s.coordinatorGoalID = g.id; c.initializeLedger(&g)
        return (s, g)
    }
    private func saveInterrupted(_ r: URL) throws -> String {
        let c = try Coordinator(directory: r); var (s, g) = owner(c, project: r.path)
        s.activeTurn = "interrupted-turn"; s.activity = "Running"
        var event = GoalReviewEvent(reason: "Original assignment", generation: 1, observedRevision: 0)
        event.delivery = "delivered"; event.turnID = "interrupted-turn"
        g.reviewEvents = [event]; g.reviewGeneration = 1
        c.state.sessions = [s]; c.state.goals = [g]; try c.persist()
        return s.id
    }
    private func restart(_ r: URL) throws -> Coordinator {
        let c = try Coordinator(directory: r)
        for s in c.state.sessions { c.claudePlugins[s.id] = r.appendingPathComponent("binding") }
        c.fakeTerminals.onLaunch = { [weak c] s in
            _ = try await c?.terminalCLIRequest(s.id, operation: "ready", body: ["binding": "binding", "threadId": s.threadID])
        }
        return c
    }
    func testInterruptedPiLeadContinuesExactlyOnceAcrossRestarts() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let id = try saveInterrupted(r)
        do {
            let c = try restart(r)
            _ = try await c.refresh(id)
            XCTAssertEqual(c.state.goals?[0].recoveredInterruptionTurnID, "interrupted-turn")
            // The killed turn's update goes again (#406); that is the one continuation.
            XCTAssertEqual(c.state.goals?[0].reviewState, "pending")
            XCTAssertEqual(c.state.goals?[0].reviewEvents?.first?.delivery, "pending"); XCTAssertEqual(c.state.goals?[0].reviewEvents?.first?.uncertainSends, 1)
            XCTAssertEqual(c.state.goals?[0].reviewGeneration, 1)
            for _ in 0..<3 { _ = try await c.refresh(id); try c.reconcileGoals() }
            XCTAssertEqual(c.state.goals?[0].reviewGeneration, 1)
        }
        let again = try restart(r); _ = try await again.refresh(id)
        XCTAssertEqual(again.state.goals?[0].reviewGeneration, 1)
    }
    func testPiManagerContextResendsWhenRoutingChangesAndCarriesAHandoff() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let c = try Coordinator(directory: r)
        var s = Session(projectID: r.path, title: "Pi manager", workspace: r.path, manager: true); s.modelChoice = pi; s.threadID = "t"
        c.state.sessions = [s]; bind(c, s); c.state.settings.goalRoutingInstructions = "Route A"
        let context = c.claudeContext(s)
        let digest = Coordinator.contextDigest(context)
        _ = try await request(c, s.id, "context", ["text": context])
        let held = try await request(c, s.id, "ready")
        XCTAssertEqual(string(held["context"]), context)
        XCTAssertEqual(string(held["appliedContextDigest"]), digest)
        c.state.settings.goalRoutingInstructions = "Route B"
        let changed = try await request(c, s.id, "ready")
        XCTAssertNil(changed["appliedContextDigest"])
        XCTAssertTrue(string(changed["context"]).contains("Route B"))
        s.handoffContext = "Read the existing handoff"; c.state.sessions = [s]
        XCTAssertTrue(c.claudeContext(s).contains("Read the existing handoff"))
    }
    #if os(macOS)
    private func local(_ r: URL) throws -> (Coordinator, Project) {
        let c = try Coordinator(directory: r);         let executable = r.appendingPathComponent("pi-cli")
        try "#!/bin/sh\nprintf '1.5.2\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        c.state.settings.piExecutable = executable.path; c.state.settings.claudeExecutable = "/bin/echo"
        c.state.settings.projectRoot = r.appendingPathComponent("projects").path
        try FileManager.default.createDirectory(atPath: c.state.settings.projectRoot, withIntermediateDirectories: true)
        let p = try c.createProject(name: "Fixture", goal: "Test Pi continuation")
        c.state.settings.modelCatalog = [pi, codex, claude].map { ModelCapability(provider: $0.provider, model: $0.model, name: $0.model, efforts: [$0.effort], defaultEffort: $0.effort, isDefault: false) }
        c.state.settings.allowedModels = [pi, codex, claude]; c.state.settings.defaultModel = pi
        c.fakeTerminals.onLaunch = { [weak c] s in
            guard let c else { return }
            _ = try await c.terminalCLIRequest(s.id, operation: "ready", body: ["binding": c.claudePlugins[s.id]!.lastPathComponent, "threadId": s.threadID])
        }
        return (c, p)
    }
    func testPiReplacementFreshLeadBudgetAndSetupErrorsAreProviderAware() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, p) = try local(r); var (s, g) = owner(c, project: p.id)
        s.reportedTurnID = "done"; s.reportedTurnStatus = "completed"; s.updatedAt = Date().addingTimeInterval(-Coordinator.freshLeadQuietPeriod)
        s.context = ContextUsage(threadID: s.threadID, tokens: 300_000)
        g.workState = "human"; g.humanActions = ["Review"]; g.freshLead = true
        c.state.sessions = [s]; c.state.goals = [g]
        XCTAssertNotNil(c.freshLeadReason(g))
        c.busy = true
        try c.replaceGoalOwner(g.id, expectedRevision: g.revision, modelChoice: pi)
        XCTAssertEqual(c.state.goals?[0].ownerReplacementModelChoice, pi)
        c.state.goals = [g]
        try c.requestFreshLead(g.id, reason: "context above budget")
        XCTAssertEqual(c.state.goals?[0].ownerReplacementReason, "context above budget")
        for task in c.goalWorkTasks.values { task.cancel() }
        c.state.sessions = []; c.state.goals = []; c.busy = false; c.state.settings.piExecutable = "/nonexistent/pi"
        let failed = try c.createGoal(title: "Unavailable Pi", detail: "", projectIDs: [p.id], modelChoice: pi)
        await c.reconcileGoalOwners()
        XCTAssertTrue(c.state.goals?.first { $0.id == failed.id }?.ownerSetupError?.contains("Pi isn't installed") == true)
        for task in c.goalWorkTasks.values { task.cancel() }
    }
    func testHandoffBetweenPiAndClaudeKeepsVisibleHistoryAndRoleTools() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, p) = try local(r); var s = Session(projectID: p.id, title: "Worker", workspace: p.path)
        s.modelChoice = pi; s.threadID = "pi-before"; c.state.sessions = [s]; bind(c, s)
        let toClaude = Task { try await c.changeModel(s.id, to: claude) }
        let snapshot = try await command(c, s.id); XCTAssertEqual(string(snapshot["operation"]), "snapshot")
        let file = try await checkpoint(c, s, piEntries: true); try await ack(c, s.id, snapshot, file); try await toClaude.value
        let second = c.state.sessions[0]
        XCTAssertEqual(second.provider, .claude); XCTAssertNotEqual(second.threadID, s.threadID)
        XCTAssertTrue(jsonText(try c.readHandoff(second, args: [:])).contains("Pi visible checkpoint"))
        let toPi = Task { try await c.changeModel(s.id, to: pi) }
        let next = try await command(c, s.id); let prior = try await checkpoint(c, second, piEntries: false)
        try await ack(c, s.id, next, prior); try await toPi.value
        let third = c.state.sessions[0]
        XCTAssertEqual(third.provider, .pi); XCTAssertNotEqual(third.threadID, second.threadID)
        XCTAssertEqual(third.conversationHistory?.map(\.provider), [.pi, .claude])
        XCTAssertTrue(jsonText(try c.readHandoff(third, args: [:])).contains("Claude visible checkpoint"))
        XCTAssertTrue(Coordinator.dynamicTools(for: third).contains { string($0["name"]) == "ymux_read_handoff" })
        c.claudeTransport?.stop()
    }
    func testFailedPiDestinationLaunchRetainsCodexBinding() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, p) = try local(r)
        let peer = try WebSocketFixture(threadLifecycle: true); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var s = Session(projectID: p.id, title: "Chat", workspace: p.path)
        s.standalone = true; s.modelChoice = codex; s.threadID = "blank-codex"
        c.state.sessions = [s]
        c.fakeTerminals.onLaunch = { _ in throw YmuxError.message("Pi failed to launch") }
        do { try await c.changeModel(s.id, to: pi); XCTFail("Should retain the old binding") }
        catch { XCTAssertTrue(error.localizedDescription.contains("Pi failed to launch")) }
        XCTAssertEqual(c.state.sessions[0].threadID, s.threadID)
        XCTAssertEqual(c.state.sessions[0].modelChoice, codex)
        XCTAssertNil(c.state.sessions[0].conversationHistory)
        let saved = try StoreReadback.snapshot(r.appendingPathComponent("ymux.sqlite"))
        XCTAssertEqual(saved.sessions[0].threadID, s.threadID)
        c.claudeTransport?.stop()
    }
    func testCodexToPiStartsNewConversationAndPiToCodexRetainsCheckpoint() async throws {
        let r = root(); defer { try? FileManager.default.removeItem(at: r) }
        let (c, p) = try local(r)
        let peer = try WebSocketFixture(threadLifecycle: true); defer { c.client.disconnect(); withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "fixture")
        var s = Session(projectID: p.id, title: "Chat", workspace: p.path); s.standalone = true; s.modelChoice = codex; s.threadID = "blank-codex"
        c.state.sessions = [s]
        try await c.changeModel(s.id, to: pi)
        let piSession = c.state.sessions[0]
        XCTAssertEqual(piSession.provider, .pi); XCTAssertNotEqual(piSession.threadID, s.threadID)
        XCTAssertEqual(piSession.conversationHistory?.last?.provider, .codex)
        let toCodex = Task { try await c.changeModel(s.id, to: codex) }
        let cmd = try await command(c, s.id); let file = try await checkpoint(c, piSession, piEntries: true)
        try await ack(c, s.id, cmd, file); try await toCodex.value
        let codexSession = c.state.sessions[0]
        XCTAssertEqual(codexSession.provider, .codex)
        XCTAssertEqual(codexSession.threadID, "replacement-thread")
        XCTAssertEqual(codexSession.conversationHistory?.last?.provider, .pi)
        XCTAssertTrue(jsonText(try c.readHandoff(codexSession, args: [:])).contains("Pi visible checkpoint"))
        c.claudeTransport?.stop()
    }
    #endif
}
