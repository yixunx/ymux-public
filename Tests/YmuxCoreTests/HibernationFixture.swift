import XCTest
@testable import YmuxCore

/// A coordinator with Claude agents that connect, answer commands and take turns, as the plugin
/// does, without any process (#390). Each launch is another connection; what it was given is kept.
@MainActor final class HibernationFixture {
    let root: URL, project: String
    private(set) var c: Coordinator
    let lead = UUID().uuidString, worker = UUID().uuidString, manager = UUID().uuidString, goal = UUID().uuidString
    /// Prompts an agent got, by session.
    var delivered: [(id: String, text: String)] = []
    var launches: [String] = [], hangUps: [String] = [], stops: [String] = []
    /// Connections now, by session.
    private var connections: [String: (binding: String, task: Task<Void, Never>)] = [:]
    private var count = 0
    /// How a launch goes: nil connects.
    var launchDelay: UInt64 = 0
    var failLaunch: ((String) -> Error?)?
    /// Starts, and waits in a dialog.
    var neverConnects = false
    /// Starts, and ends with this status before connecting.
    var exitsAtStart = false
    /// Its `ready` reaches ymux, but ymux's answer doesn't reach it (#405): the plugin gave up on the
    /// request, as when the Mac slept in between. It never polls, and its process runs on.
    var losesReadyAnswer = false
    /// Takes this many of ymux's prompts and never answers or carries them out (#406): ymux can't tell
    /// whether they arrived. What they said is kept.
    var dropsPrompts = 0
    var dropped: [(id: String, text: String)] = []
    /// Commands it dropped: offered again until ymux gives up, they're ignored, as the plugin's `lastCommand` does.
    private var droppedCommands: Set<String> = []
    var quiesce: Object = ["idle": true, "draft": "", "surfaces": ["terminal"], "queued": 0, "compacting": false, "runningTools": 0, "tasks": [String](), "schedules": [Object](), "unknown": [String]()]
    /// Runs on the main actor as `quiesce` is answered.
    var onQuiesce: ((String) -> Void)?
    var released: [String] = []
    /// Agents holding still after `quiesce`, as the plugin does: their ymux prompts are refused until `release`.
    private var holding: Set<String> = []
    /// How long a turn runs.
    var turnTime: UInt64 = 0
    /// How its turns end, as Claude Code 2.1.332 reports and records them (#390): with an answer, an
    /// API error (a `<synthetic>` row, no `turn_duration`), a refusal, or interrupted.
    enum TurnEnd { case answer, apiError, refusal, interrupted }
    var turnEnd = TurnEnd.answer
    /// How many connections each agent ever had at once.
    private(set) var mostAtOnce = 0
    private var turns = 0

    /// `waitsForUser`: its goal waits for the user (#390 phase a): `human`, with an open action, in
    /// the foreground and with no check, rather than a background goal waiting for a check.
    init(hibernates: Bool = true, waitsForUser: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-hibernation-" + UUID().uuidString)
        project = root.appendingPathComponent("projects/alpha").path
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        c = try Coordinator(directory: root.appendingPathComponent("data"))
        configure(hibernates: hibernates)
        let choice = ModelChoice(provider: .claude, model: "m", effort: "low")
        var top = Session(projectID: project, title: "Goal manager", workspace: project, manager: true); top.id = manager; top.threadID = "manager-thread"; top.modelChoice = choice
        var owner = Session(projectID: project, title: "Lead", workspace: project, manager: true); owner.id = lead; owner.threadID = "lead-thread"; owner.modelChoice = choice
        owner.parentID = manager; owner.coordinatorGoalID = goal; owner.coordinatorGeneration = 1
        var helper = Session(projectID: project, title: "Worker", workspace: project); helper.id = worker; helper.threadID = "worker-thread"; helper.modelChoice = choice
        helper.parentID = lead; helper.goalID = goal
        var item = Goal(managerID: lead, title: "Watch the queue"); item.id = goal
        item.automaticOwner = true; item.projectIDs = [project]; item.workState = "external"; item.coordinatorGeneration = 1; item.background = true; item.repairRequested = true
        item.checks = [GoalCheck(condition: "New issues", method: "gh", nextCheck: Date().addingTimeInterval(86400))]
        if waitsForUser { item.workState = "human"; item.humanActions = ["Review the pull request"]; item.background = nil; item.checks = [] }
        c.initializeLedger(&item)
        c.state.sessions = [top, owner, helper]; c.state.goals = [item]
        c.state.settings.modelCatalog = [ModelCapability(provider: .claude, model: "m", name: "M", efforts: ["low"], defaultEffort: "low", isDefault: true)]
        try c.persist()
    }
    private func configure(hibernates: Bool) {
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.state.settings.claudeExecutable = "/usr/bin/true"; c.state.settings.executable = "/nonexistent/codex"
        c.claudeProjectsDirectory = root.appendingPathComponent("claude/projects")
        c.hibernatesOnThisHost = hibernates; c.viewedTerminals = { [] }
        c.discoverProjects()
        c.terminalEnvironment = ["PATH": "/usr/bin:/bin"]
        // A start the old coordinator asked for just before `restart` may run only after it. It's no
        // start of the next coordinator's, or of the stand-in's: it would take the agent's place there.
        c.fakeTerminals.onLaunch = { [weak self, weak owner = c] s in
            guard let self, let owner, owner === self.c else { throw CancellationError() }
            try await self.launch(s)
        }
        c.fakeTerminals.buildsPlans = true
        c.fakeTerminals.onHangUp = { [weak self] id in self?.hangUps.append(id); self?.end(id) }
        c.fakeTerminals.onStop = { [weak self] id in self?.stops.append(id); self?.end(id) }
        c.fakeTerminals.running = { [weak self] id in self?.connections[id] != nil }
    }
    func tearDown() { for id in connections.keys { connections[id]?.task.cancel() }; c.stopMaintenance(); c.client.disconnect(); try? FileManager.default.removeItem(at: root) }

    /// ymux ends here, as by a crash, and starts again on the same data. Its terminals close with it.
    func restart() async throws {
        for id in connections.keys { connections[id]?.task.cancel() }
        connections = [:]
        c.stopMaintenance(); c.flushSaves(); c.client.disconnect()
        let directory = c.directory; weak let old = c
        c.terminals = nil
        c = try Coordinator(directory: root.appendingPathComponent("unused-" + UUID().uuidString))
        // The old one's store holds the data folder's lock until it's gone.
        let deadline = Date().addingTimeInterval(5)
        while old != nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        c = try Coordinator(directory: directory)
        configure(hibernates: true)
    }

    func session(_ id: String) -> Session { c.state.sessions.first { $0.id == id }! }
    func index(_ id: String) -> Int { c.state.sessions.firstIndex { $0.id == id }! }
    func texts(_ id: String) -> [String] { delivered.filter { $0.id == id }.map(\.text) }
    func until(_ what: String, _ seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        if !done() { XCTFail("timed out: " + what, file: file, line: line) }
    }
    /// The same, with the maintenance loop running meanwhile.
    func ticking(_ what: String, _ seconds: Double = 5, file: StaticString = #filePath, line: UInt = #line, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { await tick(); try? await Task.sleep(nanoseconds: 20_000_000) }
        if !done() { XCTFail("timed out: " + what, file: file, line: line) }
    }
    /// What the maintenance loop does for agents, without Codex.
    func tick(now: Date = Date()) async {
        try? c.reconcileGoals(now: now)
        try? await c.deliverGoalReviews()
        await c.deliverIdleMail(now: now.addingTimeInterval(Coordinator.idleMailGrace + 1))
        c.hibernation.nextScan = .distantPast
        c.hibernationTick(now: now)
    }

    // MARK: The agents

    private func launch(_ s: Session) async throws {
        launches.append(s.id)
        // A start still under way when ymux "crashes" (`restart`) belongs to the old coordinator:
        // it mustn't connect to the next one, or to the stand-in used while the old one goes.
        let owner = c
        if launchDelay > 0 { try await Task.sleep(nanoseconds: launchDelay) }
        guard c === owner else { throw CancellationError() }
        if let error = failLaunch?(s.id) { throw error }
        guard connections[s.id] == nil else { return }
        count += 1
        let binding = "binding-\(count)", id = s.id
        c.claudePlugins[id] = root.appendingPathComponent(binding)
        c.terminalStarted(id)
        if exitsAtStart { c.terminalEnded(id, exit: TerminalExit(status: 1, output: "No conversation found")); return }
        let task = Task { [weak self] in await self?.run(id, binding) ?? () }
        connections[id] = (binding, task); mostAtOnce = max(mostAtOnce, 1)
    }
    /// The process of an agent ends when its terminal does.
    private func end(_ id: String) { holding.remove(id); connections.removeValue(forKey: id)?.task.cancel(); c.terminalEnded(id, exit: nil) }
    /// Its process ends by itself.
    func crash(_ id: String) { holding.remove(id); connections.removeValue(forKey: id)?.task.cancel(); c.terminalEnded(id, exit: TerminalExit(status: 9, output: "")) }
    var connected: Set<String> { Set(connections.keys) }
    @discardableResult private func request(_ id: String, _ binding: String, _ operation: String, _ body: Object = [:]) async throws -> Object {
        // After `restart`, a stopped agent's last request may find the stand-in, which has no sessions.
        guard let session = c.state.sessions.first(where: { $0.id == id }) else { throw CancellationError() }
        return try await c.claudeRequest(id, operation: operation, body: ["binding": binding, "threadId": session.threadID].merging(body) { _, new in new })
    }
    private func run(_ id: String, _ binding: String) async {
        do {
            while neverConnects { try await Task.sleep(nanoseconds: 5_000_000) }
            try await request(id, binding, "ready", ["features": ["quiesce", Coordinator.verbatimPromptFeature]])
            if losesReadyAnswer { while true { try await Task.sleep(nanoseconds: 5_000_000) } }
            if session(id).provider == .claude {
                try await request(id, binding, "background", ["tasks": [String](), "taskIds": [String](), "schedules": [Object](), "unknown": [String]()])
            }
            while !Task.isCancelled {
                let command = object(try await request(id, binding, "poll", ["idle": true])["command"])
                if !command.isEmpty { try await answer(id, binding, command) }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        } catch { /* Its terminal closed. */ }
    }
    private func answer(_ id: String, _ binding: String, _ command: Object) async throws {
        let key = string(command["id"])
        switch string(command["operation"]) {
        case "quiesce":
            onQuiesce?(id)
            if quiesce["idle"] as? Bool == true { holding.insert(id) }
            try await request(id, binding, "ack", ["id": key, "result": quiesce])
        case "unanswered": break
        case "release": holding.remove(id); released.append(id); try await request(id, binding, "ack", ["id": key, "result": Object()])
        case "prompt" where holding.contains(id):
            try await request(id, binding, "ack", ["id": key, "error": "Claude is about to be stopped; prompt was not carried out"])
        case "verbatim":
            // The user's own words from the phone (#396): a turn of its own, as typed.
            let text = string(command["text"])
            delivered.append((id, text))
            try await turn(id, binding, text, command: key)
        case "prompt" where droppedCommands.contains(key): break
        case "prompt" where dropsPrompts > 0:
            dropsPrompts -= 1; droppedCommands.insert(key); dropped.append((id, string(command["text"])))
        case "prompt":
            let text = string(command["text"])
            delivered.append((id, text))
            try await turn(id, binding, text, command: key)
        default: try await request(id, binding, "ack", ["id": key, "result": Object()])
        }
    }
    private func turn(_ id: String, _ binding: String, _ text: String, command: String?) async throws {
        turns += 1
        let turn = "turn-\(turns)", row = UUID().uuidString.lowercased()
        try await request(id, binding, "event", ["kind": "started", "turnId": turn, "text": text, "row": row, "pending": 0])
        if let command { try await request(id, binding, "ack", ["id": command, "result": ["turn": ["id": turn]]]) }
        if turnTime > 0 { try await Task.sleep(nanoseconds: turnTime) }
        if session(id).provider == .claude {
            writeTurn(id, row: row, text: text)
            try await request(id, binding, "background", ["tasks": [String](), "taskIds": [String](), "schedules": [Object](), "unknown": [String]()])
        }
        switch turnEnd {
        case .answer: try await request(id, binding, "event", ["kind": "completed", "turnId": turn, "answer": "Done.", "reason": "answer", "model": "m"])
        case .apiError: try await request(id, binding, "event", ["kind": "completed", "turnId": turn, "answer": "", "reason": "error", "model": ""])
        case .refusal: try await request(id, binding, "event", ["kind": "completed", "turnId": turn, "answer": "", "reason": "refusal", "model": "m"])
        case .interrupted: try await request(id, binding, "event", ["kind": "completed", "turnId": turn, "answer": "", "aborted": true, "reason": "aborted", "model": "m"])
        }
        if session(id).provider == .claude {
            try await request(id, binding, "poll", ["row": row + "-end", "permissionMode": "default", "permissionModeThread": session(id).threadID, "permissionModeAge": 1])
        }
    }
    func transcript(_ id: String) -> URL { c.claudeProjectsDirectory.appendingPathComponent("p/\(session(id).threadID).jsonl") }
    private func writeTurn(_ id: String, row: String, text: String) {
        let file = transcript(id)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let prompt: Object = ["type": "user", "uuid": row, "message": ["role": "user", "content": text]]
        let rows: [Object]
        switch turnEnd {
        case .answer: rows = [prompt, ["type": "assistant", "uuid": UUID().uuidString, "message": ["model": "m", "stop_reason": "end_turn", "content": [["type": "text", "text": "Done."]]]],
                              ["type": "system", "subtype": "turn_duration", "uuid": UUID().uuidString]]
        case .apiError: rows = [prompt, ["type": "assistant", "uuid": UUID().uuidString, "isApiErrorMessage": true, "message": ["model": "<synthetic>", "stop_reason": "stop_sequence", "content": [["type": "text", "text": "Please run /login · API Error: 401"]]]]]
        case .refusal: rows = [prompt, ["type": "system", "subtype": "model_refusal", "uuid": UUID().uuidString]]
        case .interrupted: rows = [prompt, ["type": "user", "uuid": UUID().uuidString, "message": ["role": "user", "content": [["type": "text", "text": "[Request interrupted by user]"]]]]]
        }
        let lines = rows.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) + "\n" }.joined()
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = try! FileHandle(forWritingTo: file); _ = try? handle.seekToEnd(); try? handle.write(contentsOf: Data(lines.utf8)); try? handle.close()
    }

    /// Connects the agent and has it finish a turn.
    func start(_ ids: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
        for id in ids {
            try await c.send(id, text: "Begin")
            await until("turn of \(session(id).title)", file: file, line: line) { self.session(id).reportedTurnStatus.map { ["completed", "failed", "interrupted"].contains($0) } == true && self.session(id).claudePermissionMode != nil }
        }
        // Their reports to their lead and its updates are settled.
        c.state.supervisorUpdates = []
        for i in (c.state.goals ?? []).indices { c.state.goals?[i].reviewState = "none"; c.state.goals?[i].reviewEvents = [] }
        delivered = []
    }
    /// Everything about the agent happened this long ago.
    func age(_ ids: [String], _ seconds: TimeInterval = 3600) {
        let then = Date().addingTimeInterval(-seconds)
        for id in ids {
            c.state.sessions[index(id)].updatedAt = then; c.terminalStartedAt[id] = then; c.turnStartedAt[id] = then.addingTimeInterval(-1)
            c.hibernation.retryAfter[id] = nil; c.hibernation.lastViewed[id] = nil
        }
        for i in c.state.receipts.indices where ids.contains(c.state.receipts[i].sessionID) { c.state.receipts[i].time = then }
    }
    /// Started, used and idle for an hour.
    func settle(_ ids: [String]? = nil) async throws {
        let ids = ids ?? [lead, worker]
        try await start(ids); age(ids)
    }
    func hibernate(_ id: String, file: StaticString = #filePath, line: UInt = #line) async {
        let blockers = c.hibernationBlockers(id)
        XCTAssertEqual(blockers, [], file: file, line: line)
        do { try await c.hibernateNow(id) } catch { XCTFail(error.localizedDescription, file: file, line: line) }
        XCTAssertTrue(session(id).isHibernated, file: file, line: line)
    }
    var log: String { (try? String(contentsOf: c.directory.appendingPathComponent("hibernation.log"), encoding: .utf8)) ?? "" }
}
