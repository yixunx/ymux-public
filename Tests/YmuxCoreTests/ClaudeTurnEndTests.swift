import XCTest
@testable import YmuxCore

/// #384: a Claude turn whose end never reached ymux. The plugin saves each turn's end; at
/// connect ymux reads those, then Claude Code's history, before it calls a turn interrupted.
final class ClaudeTurnEndTests: XCTestCase {
    private func directory() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-turn-ends-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    /// A lead and its worker, both Claude, each in a running turn when ymux went away.
    @MainActor private func save(_ root: URL, configure: (inout Session, inout Goal) -> Void = { _, _ in }) throws -> (lead: String, worker: String) {
        let c = try Coordinator(directory: root)
        var lead = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true)
        lead.modelChoice = ModelChoice(provider: .claude, model: "test", effort: "low")
        lead.threadID = "lead-thread"; lead.activeTurn = "lead-turn"; lead.activity = "Running"
        var goal = Goal(managerID: lead.id, title: "Background work")
        goal.automaticOwner = true; goal.projectIDs = [root.path]; goal.workState = "agent"; goal.background = true
        goal.coordinatorGeneration = 1; lead.coordinatorGoalID = goal.id; lead.coordinatorGeneration = 1
        goal.reviewGeneration = 1
        var event = GoalReviewEvent(reason: "Original work", generation: 1, observedRevision: 0)
        event.delivery = "delivered"; event.turnID = "lead-turn"; goal.reviewEvents = [event]
        configure(&lead, &goal)
        var worker = Session(projectID: root.path, title: "Worker", workspace: root.path)
        worker.modelChoice = lead.modelChoice; worker.threadID = "worker-thread"; worker.parentID = lead.id; worker.goalID = goal.id
        worker.activeTurn = "worker-turn"; worker.activity = "Running"
        c.state.sessions = [lead, worker]; c.initializeLedger(&goal); c.state.goals = [goal]
        try c.persist()
        return (lead.id, worker.id)
    }
    @MainActor private func open(_ root: URL) throws -> Coordinator {
        let c = try Coordinator(directory: root)
        c.claudeProjectsDirectory = root.appendingPathComponent("claude-projects")
        for s in c.state.sessions { c.claudePlugins[s.id] = root.appendingPathComponent("binding") }
        return c
    }
    @MainActor private func connect(_ c: Coordinator, _ id: String) async throws {
        let thread = session(c, id).threadID
        _ = try await c.claudeRequest(id, operation: "ready", body: ["binding": "binding", "threadId": thread])
    }
    @MainActor private func send(_ c: Coordinator, _ id: String, _ body: Object) async throws {
        _ = try await c.claudeRequest(id, operation: "event", body: body.merging(["binding": "binding"]) { mine, _ in mine })
    }
    @MainActor private func session(_ c: Coordinator, _ id: String) -> Session { c.state.sessions.first { $0.id == id }! }
    private func folder(_ root: URL, _ id: String) -> URL { root.appendingPathComponent("claude/\(id)/turn-ends") }
    private func end(_ turn: String, thread: String = "lead-thread", _ extra: Object = [:]) -> Object {
        ["kind": "completed", "threadId": thread, "turnId": turn, "answer": "Answer of \(turn)", "aborted": false, "reason": "answer", "model": "claude-x", "previous": ""]
            .merging(extra) { _, new in new }
    }
    private func write(_ root: URL, _ id: String, _ value: Object, name: String? = nil) throws {
        try write(root, id, data: JSONSerialization.data(withJSONObject: value), name: name ?? string(value["turnId"]) + ".json")
    }
    private func write(_ root: URL, _ id: String, data: Data, name: String) throws {
        try FileManager.default.createDirectory(at: folder(root, id), withIntermediateDirectories: true)
        try data.write(to: folder(root, id).appendingPathComponent(name))
    }
    private func saved(_ root: URL, _ id: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder(root, id).path)) ?? []).sorted()
    }
    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
    /// What a crash would leave on disk now.
    private func copyOfData(_ root: URL) throws -> URL {
        let copy = directory(); try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: root.path) where name.hasPrefix("ymux.sqlite") {
            try FileManager.default.copyItem(at: root.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        return copy
    }
    @MainActor private func reports(_ c: Coordinator, from worker: String) -> [SupervisorUpdate] {
        (c.state.supervisorUpdates ?? []).filter { $0.sourceID == worker && $0.kind.hasPrefix("Turn") }
    }

    // MARK: A saved end

    /// The issue's case: the turn ended, its report didn't arrive, ymux restarted.
    @MainActor func testASavedEndIsRecordedInsteadOfAnInterruption() async throws {
        let root = directory(), (lead, worker) = try save(root)
        try write(root, lead, end("lead-turn"))
        try write(root, worker, end("worker-turn", thread: "worker-thread"))
        let c = try open(root)
        try await connect(c, lead); try await connect(c, worker)
        for (id, answer) in [(lead, "Answer of lead-turn"), (worker, "Answer of worker-turn")] {
            XCTAssertEqual(session(c, id).reportedTurnStatus, "completed")
            XCTAssertEqual(session(c, id).lastOutcome, "completed")
            XCTAssertEqual(session(c, id).latestOutput, answer)
            XCTAssertEqual(session(c, id).lastModelUsed, "claude-x")
            XCTAssertNil(session(c, id).activeTurn); XCTAssertEqual(session(c, id).activity, "Idle")
            XCTAssertEqual(saved(root, id), [], "deleted once recorded")
        }
        XCTAssertEqual(c.state.goals![0].coordinatorResult, "Answer of lead-turn")
        XCTAssertEqual(c.state.goals![0].reviewEvents!.first!.delivery, "consumed")
        XCTAssertFalse(c.state.goals![0].repairRequested, "nothing to repair: the turn finished")
        XCTAssertEqual(reports(c, from: worker).map(\.detail), ["Answer of worker-turn"], "the manager hears it once")
        // Nothing continues a lead that finished.
        c.fakeTerminals.onLaunch = { _ in }
        try await c.refresh(lead)
        XCTAssertNil(c.state.goals![0].recoveredInterruptionTurnID)

        // Another restart, and the report arriving after all, change nothing.
        c.flushSaves()
        let again = try open(copyOfData(root))
        try await connect(again, worker)
        try await send(again, worker, end("worker-turn", thread: "worker-thread", ["answer": "Late copy"]))
        XCTAssertEqual(reports(again, from: worker).map(\.detail), ["Answer of worker-turn"])
        XCTAssertEqual(session(again, worker).latestOutput, "Answer of worker-turn")
    }

    @MainActor func testASavedEndKeepsHowTheTurnEnded() async throws {
        for (fields, status) in [(["aborted": true, "reason": "aborted"] as Object, "interrupted"), (["reason": "error", "answer": ""], "failed"), (["reason": "refusal"], "failed")] {
            let root = directory(), (lead, _) = try save(root)
            try write(root, lead, end("lead-turn", fields))
            let c = try open(root)
            try await connect(c, lead)
            XCTAssertEqual(session(c, lead).reportedTurnStatus, status)
            XCTAssertEqual(saved(root, lead), [])
        }
    }

    @MainActor func testATurnWithNoEndIsInterruptedAsBefore() async throws {
        let root = directory(), (lead, worker) = try save(root)
        try write(root, worker, end("worker-turn", thread: "worker-thread"))
        let c = try open(root)
        try await connect(c, lead)
        XCTAssertEqual(session(c, lead).reportedTurnStatus, "interrupted")
        XCTAssertEqual(session(c, lead).reportedTurnID, "lead-turn")
        XCTAssertEqual(saved(root, worker), ["worker-turn.json"], "another session's file is its own")
    }

    /// A file of an older turn, another conversation or another turn's name changes nothing.
    @MainActor func testFilesThatArentTheRunningTurnsDoNothingAndGoAway() async throws {
        let root = directory()
        let (lead, _) = try save(root) { lead, _ in lead.reportedTurnID = "earlier"; lead.reportedTurnStatus = "completed" }
        try write(root, lead, end("earlier", ["answer": "Old", "aborted": true]))
        try write(root, lead, end("older", ["previous": "oldest"]))
        try write(root, lead, end("lead-turn", thread: "cleared-thread"))
        try write(root, lead, end("other", thread: "cleared-thread", ["previous": "earlier"]))
        try write(root, lead, end("lead-turn"), name: "renamed.json")
        let c = try open(root)
        try await connect(c, lead)
        XCTAssertEqual(session(c, lead).reportedTurnID, "lead-turn")
        XCTAssertEqual(session(c, lead).reportedTurnStatus, "interrupted")
        XCTAssertEqual(session(c, lead).threadID, "lead-thread")
        XCTAssertNotEqual(session(c, lead).latestOutput, "Old")
        XCTAssertEqual(saved(root, lead), [])
    }

    /// ymux already has a newer turn: leftovers of turns before it stay old.
    @MainActor func testLeftoversNeverReplaceANewerTurn() async throws {
        let root = directory()
        let (lead, _) = try save(root) { lead, _ in
            lead.activeTurn = nil; lead.activity = "Idle"; lead.reportedTurnID = "newest"; lead.reportedTurnStatus = "completed"; lead.latestOutput = "Newest"
        }
        try write(root, lead, end("lead-turn", ["previous": "before"]))
        try write(root, lead, end("newest", ["answer": "Again", "aborted": true, "previous": "lead-turn"]))
        let c = try open(root)
        try await connect(c, lead)
        XCTAssertEqual(session(c, lead).reportedTurnID, "newest")
        XCTAssertEqual(session(c, lead).reportedTurnStatus, "completed")
        XCTAssertEqual(session(c, lead).latestOutput, "Newest")
        XCTAssertEqual(saved(root, lead), [])
    }

    /// Claude started and finished another turn while ymux didn't answer: both are recorded, in order.
    @MainActor func testTurnsThatFollowedInTheSameConversationAreRecordedInOrder() async throws {
        let root = directory(), (_, worker) = try save(root)
        try write(root, worker, end("third", thread: "worker-thread", ["previous": "second"]))
        try write(root, worker, end("worker-turn", thread: "worker-thread"))
        try write(root, worker, end("second", thread: "worker-thread", ["previous": "worker-turn"]))
        try write(root, worker, end("unrelated", thread: "worker-thread", ["previous": "elsewhere"]))
        let c = try open(root)
        try await connect(c, worker)
        XCTAssertEqual(session(c, worker).reportedTurnID, "third")
        XCTAssertEqual(session(c, worker).latestOutput, "Answer of third")
        XCTAssertEqual(saved(root, worker), [])
        XCTAssertEqual(reports(c, from: worker).map(\.detail), ["Answer of third"], "pending reports of one session are one")
    }

    /// The running turn's own end is lost but a later turn's isn't.
    @MainActor func testATurnWithoutAnEndDoesntHideTheOneAfterIt() async throws {
        let root = directory(), (lead, _) = try save(root)
        try write(root, lead, end("next", ["previous": "lead-turn"]))
        let c = try open(root)
        try await connect(c, lead)
        XCTAssertEqual(session(c, lead).reportedTurnID, "next")
        XCTAssertEqual(session(c, lead).reportedTurnStatus, "completed")
    }

    @MainActor func testDamagedFilesAreIgnoredAndRemoved() async throws {
        let root = directory(), (lead, _) = try save(root)
        let whole = try JSONSerialization.data(withJSONObject: end("lead-turn"))
        var oversized = end("lead-turn"); oversized["answer"] = String(repeating: "x", count: 5 << 20)
        let damaged: [Data] = try [Data(), whole.dropLast(8), Data("[]".utf8), JSONSerialization.data(withJSONObject: oversized),
                                   JSONSerialization.data(withJSONObject: end("lead-turn", ["kind": "started"])), JSONSerialization.data(withJSONObject: end("another"))]
        for data in damaged {
            let copy = directory()
            try FileManager.default.copyItem(at: root, to: copy)
            try write(copy, lead, data: data, name: "lead-turn.json")
            try write(copy, lead, data: whole, name: "lead-turn.json.tmp")
            let c = try open(copy)
            try await connect(c, lead)
            XCTAssertEqual(session(c, lead).reportedTurnStatus, "interrupted", "\(data.count) bytes")
            XCTAssertEqual(saved(copy, lead), [])
        }
        // A link isn't followed.
        let target = root.appendingPathComponent("elsewhere.json"); try whole.write(to: target)
        try FileManager.default.createDirectory(at: folder(root, lead), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder(root, lead).appendingPathComponent("lead-turn.json"), withDestinationURL: target)
        let c = try open(root)
        try await connect(c, lead)
        XCTAssertEqual(session(c, lead).reportedTurnStatus, "interrupted")
        XCTAssertEqual(saved(root, lead), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    /// The report arrives: its file goes once the turn is on disk, and a copy changes nothing.
    @MainActor func testAReportThatArrivesDeletesItsFileOnceSaved() async throws {
        let root = directory(), (lead, worker) = try save(root)
        let c = try open(root)
        try await connect(c, worker)
        try await send(c, worker, ["kind": "started", "threadId": "worker-thread", "turnId": "next"])
        try write(root, worker, end("worker-turn", thread: "worker-thread"))
        try write(root, worker, end("next", thread: "worker-thread"))
        try write(root, worker, end("after", thread: "worker-thread", ["previous": "next"]))
        try write(root, lead, end("next", thread: "worker-thread"))
        try await send(c, worker, end("next", thread: "worker-thread", ["previous": "worker-turn"]))
        XCTAssertEqual(session(c, worker).reportedTurnStatus, "completed")
        try await until { saved(root, worker) == ["after.json"] }
        XCTAssertEqual(saved(root, lead), ["next.json"])
        XCTAssertEqual(session(try open(copyOfData(root)), worker).reportedTurnID, "next", "saved before the file went")
        // The heartbeat's copy of the same report.
        try await send(c, worker, end("next", thread: "worker-thread", ["answer": "Copy"]))
        XCTAssertEqual(session(c, worker).latestOutput, "Answer of next")
        // A refused report's file isn't needed either.
        try write(root, worker, end("gone", thread: "cleared"))
        c.state.sessions[1].previousThreadIDs = ["cleared"]
        try await send(c, worker, end("gone", thread: "cleared"))
        try await until { saved(root, worker) == ["after.json"] }
        XCTAssertEqual(session(c, worker).reportedTurnID, "next")
        // A report without an ID, or one that isn't a file name, touches nothing.
        try await send(c, worker, ["kind": "completed", "threadId": "worker-thread", "turnId": "../turn-ends/after", "previous": "..", "answer": "x"])
        XCTAssertEqual(saved(root, worker), ["after.json"])
    }

    @MainActor func testTheFolderIsPrivate() async throws {
        let root = directory(), (lead, _) = try save(root)
        let c = try open(root); c.claudePlugins = [:]
        let transport = try ClaudeTransport(); try await transport.start(); defer { transport.stop() }
        let plugin = try transport.installPlugin(session: session(c, lead), directory: root)
        for path in [folder(root, lead), folder(root, lead).deletingLastPathComponent()] {
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700, path.path)
        }
        XCTAssertTrue(try String(contentsOf: plugin.appendingPathComponent("hooks/register.js"), encoding: .utf8).contains(folder(root, lead).lastPathComponent))
    }

    /// A session that changed goals meanwhile, or whose conversation did, reports as it would have live.
    @MainActor func testASavedEndFollowsTheSessionAsItIsNow() async throws {
        let root = directory(), (lead, worker) = try save(root)
        try write(root, worker, end("worker-turn", thread: "worker-thread"))
        try write(root, lead, end("lead-turn"))
        let c = try open(root)
        let other = Goal(managerID: lead, title: "Other")
        c.state.goals?.append(other)
        c.state.sessions[1].goalID = other.id
        c.state.sessions[0].threadID = "new-thread"
        try await connect(c, worker); try await connect(c, lead)
        XCTAssertEqual(session(c, worker).reportedTurnStatus, "completed")
        XCTAssertEqual(session(c, worker).goalID, other.id)
        XCTAssertEqual(session(c, lead).reportedTurnStatus, "interrupted", "that end was another conversation's")
    }

    // MARK: The history

    private let prompt = "c1922c60-037d-40ff-ba7d-5e94ea8e8cd1"
    private func user(_ content: Any, _ extra: Object = [:]) -> Object { ["type": "user", "uuid": UUID().uuidString, "isSidechain": false, "message": ["role": "user", "content": content]].merging(extra) { _, new in new } }
    private var toolResult: Object { user([["type": "tool_result", "content": "hi"]]) }
    private func assistant(_ text: String?, stop: Any = "end_turn", model: String = "claude-haiku-5-5", _ extra: Object = [:]) -> Object {
        let block: Object = text.map { ["type": "text", "text": $0] } ?? ["type": "tool_use", "name": "Bash"]
        return (["type": "assistant", "uuid": UUID().uuidString, "isSidechain": false, "message": ["role": "assistant", "model": model, "stop_reason": stop, "content": [block]] as Object] as Object).merging(extra) { _, new in new }
    }
    private var call: Object { assistant(nil, stop: "tool_use") }
    private func system(_ subtype: String) -> Object { ["type": "system", "subtype": subtype, "uuid": UUID().uuidString, "isSidechain": false] }
    private var ended: Object { system("turn_duration") }
    private func queue(_ operation: String) -> Object { ["type": "queue-operation", "operation": operation] }
    /// What Claude Code writes when it starts again, and other records that aren't the conversation.
    private let records: [Object] = [["type": "mode", "mode": "normal"], ["type": "permission-mode"], ["type": "last-prompt"], ["type": "file-history-snapshot"], ["type": "attachment", "uuid": "a", "attachment": ["type": "date"]]]
    private func history(_ rows: [Object], before: [Object] = [], tail: String = "\n") -> Data {
        let start = user("Do the work", ["uuid": prompt])
        let lines = (before + [start] + rows).map { String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        return Data((lines.joined(separator: "\n") + tail).utf8)
    }
    /// The status ymux gives the running turn with this history and no saved end.
    @MainActor private func status(_ history: Data, row: String?, turn: String = "lead-turn", before: (URL, String) throws -> Void = { _, _ in }) async throws -> (status: String?, output: String) {
        let root = directory()
        let (lead, _) = try save(root) { lead, _ in lead.activeTurn = nil; lead.activity = "Idle" }
        do {
            let c = try open(root)
            var started: Object = ["kind": "started", "threadId": "lead-thread", "turnId": "lead-turn"]
            started["row"] = row
            try await send(c, lead, started)
            if turn != "lead-turn" { c.state.sessions[0].activeTurn = turn }
            try c.persist(); c.flushSaves()
        }
        let file = root.appendingPathComponent("claude-projects/some-project/lead-thread.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try history.write(to: file)
        try before(root, lead)
        let c = try open(root)
        try await connect(c, lead)
        XCTAssertNil(session(c, lead).activeTurn)
        return (session(c, lead).reportedTurnStatus, session(c, lead).latestOutput)
    }

    @MainActor func testAnExplicitEndInTheHistoryIsACompletedTurn() async throws {
        let whole: [[Object]] = [
            [assistant("The answer."), ended],
            [call, toolResult, assistant("Checking.", stop: "tool_use"), call, toolResult, assistant("Part one."), assistant("The answer."), ended],
            // Subagents' rows, records, a retried API call, a message queued and taken during the turn.
            [call, assistant("Subagent", ["isSidechain": true]), user("Subagent's task", ["isSidechain": true]), toolResult, system("api_error"), queue("enqueue"), queue("remove"), assistant("The answer.\n"), ended] + records,
            [queue("dequeue"), assistant("The answer."), system("stop_hook_summary"), ended, system("away_summary")],
        ]
        for rows in whole {
            let result = try await status(history(rows, before: [user("Earlier"), assistant("Earlier answer"), ended]), row: prompt)
            XCTAssertEqual(result.status, "completed", "\(rows)"); XCTAssertEqual(result.output, "The answer.")
        }
        // A turn that starts far from the end of a long history.
        let long = [call, user([["type": "tool_result", "content": String(repeating: "x", count: 3 << 20)]]), assistant("The answer."), ended]
        let result = try await status(history(long), row: prompt)
        XCTAssertEqual(result.status, "completed")
        // A saved end comes first.
        let both = try await status(history([assistant("The answer."), ended]), row: prompt) { root, lead in try write(root, lead, end("lead-turn")) }
        XCTAssertEqual(both.output, "Answer of lead-turn")
    }

    /// Everything the history doesn't show as finished stays interrupted. The rows are what
    /// Claude Code 2.1.332 wrote for each (docs/verification.md).
    @MainActor func testAnythingElseInTheHistoryStaysInterrupted() async throws {
        let synthetic = assistant("No response requested.", stop: "stop_sequence", model: "<synthetic>")
        let apiError = assistant("API Error: 400", stop: "stop_sequence", model: "<synthetic>", ["isApiErrorMessage": true])
        let unfinished: [(String, [Object])] = [
            ("killed before any reply", []),
            ("killed mid-reply, resumed", [synthetic]),
            ("killed mid-reply, resumed, with an end marker", [synthetic, ended]),
            ("killed in a tool call", [call]),
            ("killed in a tool call, resumed", [call, toolResult, synthetic]),
            ("stopped by the person mid-reply", [assistant("half of it", stop: NSNull()), user([["type": "text", "text": "[Request interrupted by user]"]])]),
            ("stopped by the person, resumed", [assistant("half of it", stop: NSNull()), user([["type": "text", "text": "[Request interrupted by user]"]]), synthetic]),
            ("stopped by the person in a tool call", [call, toolResult, user([["type": "text", "text": "[Request interrupted by user for tool use]"]])]),
            ("half a reply", [assistant("half of it", stop: NSNull())]),
            ("half a reply and an end marker", [assistant("half of it", stop: NSNull()), ended]),
            ("a whole reply with no end marker", [call, toolResult, assistant("The answer.")]),
            ("an API error", [apiError]), ("an API error after tools", [call, toolResult, apiError]),
            ("a usage limit", [assistant("API Error: Request rejected (429)", stop: "stop_sequence", model: "<synthetic>", ["isApiErrorMessage": true, "error": "rate_limit"])]),
            ("a refusal", [assistant("no", stop: "refusal"), system("model_refusal_no_fallback"), apiError]),
            ("out of tokens", [assistant("too long", stop: "max_tokens"), ended]),
            ("out of tokens, continued by Claude Code", [assistant("too long", stop: "max_tokens"), user("Output token limit hit.", ["isMeta": true]), assistant("The answer."), ended]),
            ("compacted during the turn", [call, toolResult, system("compact_boundary"), user("This session is being continued", ["isCompactSummary": true]), assistant("The answer."), ended]),
            ("compacted after the turn", [assistant("The answer."), ended, system("compact_boundary")]),
            ("only a subagent's answer", [call, assistant("Subagent", ["isSidechain": true]), ["type": "system", "subtype": "turn_duration", "isSidechain": true]]),
            ("a notification in flight", [assistant("The answer."), ended, queue("enqueue")]),
            ("a notification in flight, after the prompt's own record", [queue("dequeue"), assistant("The answer."), ended, queue("enqueue")]),
            ("another turn began", [assistant("The answer."), ended, user("<task-notification>")]),
            ("another turn finished", [assistant("The answer."), ended, user("Next"), assistant("Next answer"), ended]),
            ("a message joined the turn", [call, toolResult, user("Also this"), assistant("The answer."), ended]),
            ("more after the end", [assistant("The answer."), ended, assistant("More")]),
            ("two ends", [assistant("The answer."), ended, ended]),
            ("an answer before a tool", [assistant("The answer."), call, toolResult, ended]),
            ("no text", [assistant(""), ended]),
        ]
        for (name, rows) in unfinished {
            let result = try await status(history(rows, before: [user("Earlier"), assistant("Earlier answer"), ended]), row: prompt)
            XCTAssertEqual(result.status, "interrupted", name)
            XCTAssertEqual(result.output, "", name)
        }
        let whole = [assistant("The answer."), ended]
        let cutOff = try await status(history(whole, tail: "\n{\"type\":\"user\",\"mess"), row: prompt); XCTAssertEqual(cutOff.status, "interrupted", "a line cut off")
        let noRow = try await status(history(whole), row: nil); XCTAssertEqual(noRow.status, "interrupted", "an older plugin")
        let unknownRow = try await status(history(whole), row: "unknown"); XCTAssertEqual(unknownRow.status, "interrupted", "a row that isn't there")
        let otherTurn = try await status(history(whole), row: prompt, turn: "other-turn"); XCTAssertEqual(otherTurn.status, "interrupted", "another turn's row")
        let quoted = try await status(history([assistant("\"uuid\":\"" + "x"), ended], before: []), row: "x"); XCTAssertEqual(quoted.status, "interrupted", "a quoted row")
        let sidechain = try await status(history(whole).split(separator: 10).map { String(decoding: $0, as: UTF8.self).replacingOccurrences(of: "\"isSidechain\":false", with: "\"isSidechain\":true") }.joined(separator: "\n").data(using: .utf8)!, row: prompt)
        XCTAssertEqual(sidechain.status, "interrupted", "a subagent's prompt")
    }

    // MARK: The plugin

    #if canImport(JavaScriptCore)
    @MainActor private func hooks() -> ClaudeOwnerRecoveryTests.PluginHooks { ClaudeOwnerRecoveryTests.PluginHooks() }
    @MainActor private func saved(_ p: ClaudeOwnerRecoveryTests.PluginHooks) -> [String: Object] {
        ((p.context.objectForKeyedSubscript("files").toDictionary() ?? [:]) as? [String: String] ?? [:]).mapValues { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? Object ?? [:] }
    }
    @MainActor private func finish(_ p: ClaudeOwnerRecoveryTests.PluginHooks, _ turn: String, answer: String = "Done", _ extra: [String: Any] = [:]) {
        p.fire("turn.start", ["turnId": turn, "text": "go"])
        p.fire("turn.complete", ["turnId": turn, "answer": answer, "isAborted": false, "reason": "answer", "usage": ["model": "claude-x"]].merging(extra) { _, new in new })
    }

    /// The plugin's own file, written before it reports the turn, is what ymux reads back.
    @MainActor func testThePluginSavesTheEndBeforeItReportsIt() async throws {
        let p = hooks()
        p.context.evaluateScript("failing = ['event', 'checkpoint-start', 'poll', 'background']")
        p.fire("turn.start", ["turnId": "worker-turn", "text": "go"]); _ = p.take()
        p.fire("turn.complete", ["turnId": "worker-turn", "answer": "Finished 😀", "isAborted": false, "reason": "answer", "usage": ["model": "claude-x"]])
        let order = p.take().map(\.0)
        XCTAssertEqual(order.first, "fs.write", "before any request, which can take 30 s: \(order)")
        XCTAssertTrue(order.contains("background") && order.contains("event"))
        XCTAssertEqual(saved(p).keys.sorted(), ["/data/turn-ends/worker-turn.json"])
        p.fire("turn.complete", ["turnId": "child", "agentId": "a1", "answer": "x", "isAborted": false, "reason": "answer"])
        XCTAssertEqual(saved(p).count, 1, "a subagent's turn isn't the session's")
        XCTAssertEqual(p.failures, [])

        let root = directory(), (_, worker) = try save(root)
        var file = try XCTUnwrap(saved(p).values.first); file["threadId"] = "worker-thread"
        try write(root, worker, file)
        let c = try open(root)
        try await connect(c, worker)
        XCTAssertEqual(session(c, worker).reportedTurnStatus, "completed")
        XCTAssertEqual(session(c, worker).latestOutput, "Finished 😀")
    }

    /// `Stop` comes before the turn's end. With no answer from ymux it lets the turn end after a
    /// second, and the report it started is still the only one sent, before the turn's own.
    @MainActor func testStopDoesntHoldUpTheSaveWhenYmuxDoesntAnswer() throws {
        let p = hooks()
        p.context.evaluateScript("""
        const answer = $.http.fetch; var stopped = false;
        $.http.fetch = (url, init) => url.endsWith('/background') ? new Promise(resolve => { held.background = () => resolve(answer(url, init)); }) : answer(url, init);
        hooks['classic.Stop'][0].handler($, {background_tasks: [{id: 'b1', type: 'shell', status: 'running', description: 'build'}]}, async () => { stopped = true; });
        """)
        XCTAssertFalse(p.context.objectForKeyedSubscript("stopped").toBool())
        XCTAssertEqual(p.elapse(), [1000])
        XCTAssertTrue(p.context.objectForKeyedSubscript("stopped").toBool())
        p.fire("turn.complete", ["turnId": "turn-1", "answer": "Done", "isAborted": false, "reason": "answer"])
        XCTAssertEqual(saved(p).keys.sorted(), ["/data/turn-ends/turn-1.json"])
        p.context.evaluateScript("held.background()")
        XCTAssertEqual(p.take().map(\.0).filter { ["background", "event"].contains($0) }, ["background", "event"])
        XCTAssertEqual(p.failures, [])
    }

    /// Changes while a report has no answer become one more report, with the latest list.
    @MainActor func testBackgroundReportsWhileOneIsPendingBecomeOne() throws {
        let p = hooks()
        p.context.evaluateScript("""
        const answer = $.http.fetch; var pending = [];
        $.http.fetch = (url, init) => url.endsWith('/background') ? new Promise((resolve, reject) => pending.push({ok: () => resolve(answer(url, init)), fail: () => reject(new Error('timed out'))})) : answer(url, init);
        """)
        for id in ["b1", "b2", "b3"] { p.fire("tool.call", ["tool": "Bash", "command": id], result: ["result": ["backgroundTaskId": id]]) }
        XCTAssertEqual(p.context.evaluateScript("pending.length").toInt32(), 1)
        p.context.evaluateScript("pending.shift().fail()")
        XCTAssertEqual(p.context.evaluateScript("pending.length").toInt32(), 1)
        p.context.evaluateScript("pending.shift().ok()")
        XCTAssertEqual(p.context.evaluateScript("pending.length").toInt32(), 0)
        XCTAssertEqual(p.take().filter { $0.0 == "background" }.map { $0.1["taskIds"] as? [String] ?? [] }, [["b1", "b2", "b3"]])
        p.fire("tool.call", ["tool": "TaskStop"], result: ["result": ["task_id": "b1"]])
        p.context.evaluateScript("pending.shift().ok()")
        XCTAssertEqual(p.take().filter { $0.0 == "background" }.map { $0.1["taskIds"] as? [String] ?? [] }, [["b2", "b3"]])
        XCTAssertEqual(p.failures, [])
    }

    @MainActor func testAFailedOrSlowSaveNeverHoldsUpTheTurnsEnd() throws {
        for writing in ["fails", "slow"] {
            let p = hooks()
            p.context.evaluateScript("writing = '\(writing)'")
            finish(p, "turn-1")
            if writing == "slow" {
                XCTAssertFalse(p.take().contains { $0.0 == "event" && string($0.1["kind"]) == "completed" })
                XCTAssertEqual(p.elapse(), [1000], "waits at most a second")
            }
            XCTAssertTrue(p.take().contains { $0.0 == "event" && string($0.1["kind"]) == "completed" }, writing)
            XCTAssertEqual(saved(p).count, 0)
            // The next turn names the one before, so ymux can delete what a late write leaves.
            p.context.evaluateScript("if (held.write) { held.write(); } writing = ''")
            finish(p, "turn-2")
            let report = try XCTUnwrap(p.take().last { $0.0 == "event" && string($0.1["kind"]) == "completed" })
            XCTAssertEqual(string(report.1["previous"]), "turn-1")
            XCTAssertEqual(saved(p).keys.contains("/data/turn-ends/turn-2.json"), true)
            XCTAssertEqual(p.failures, [])
        }
    }

    @MainActor func testTheSavedEndIsBoundedAndItsNameIsAFileName() throws {
        let p = hooks()
        finish(p, "turn-1", answer: String(repeating: "\u{1}", count: 900_000))
        let text = try XCTUnwrap((p.context.objectForKeyedSubscript("files").toDictionary() as? [String: String])?.values.first)
        XCTAssertLessThan(text.utf8.count, Coordinator.claudeTurnEndLimit)
        finish(p, "../escape"); finish(p, "a/b"); finish(p, "")
        XCTAssertEqual(saved(p).keys.sorted(), ["/data/turn-ends/turn-1.json"])
        // Without a folder (an older ymux) nothing is saved and the report still goes.
        p.context.evaluateScript("delete connection.turnEnds"); _ = p.take()
        finish(p, "turn-9")
        XCTAssertTrue(p.take().contains { $0.0 == "event" && string($0.1["turnId"]) == "turn-9" && string($0.1["kind"]) == "completed" })
        XCTAssertEqual(saved(p).count, 1)
    }

    /// After `/clear` the next turn follows none of the new conversation's.
    @MainActor func testTheTurnBeforeIsNamedOnlyInItsOwnConversation() throws {
        let p = hooks()
        finish(p, "turn-1")
        p.context.evaluateScript("$.session.id = async () => 'cleared'")
        finish(p, "turn-2"); finish(p, "turn-3")
        XCTAssertEqual(saved(p).mapValues { string($0["threadId"]) + " " + string($0["previous"]) },
                       ["/data/turn-ends/turn-1.json": "owner-thread ", "/data/turn-ends/turn-2.json": "cleared ", "/data/turn-ends/turn-3.json": "cleared turn-2"])
    }

    @MainActor func testTheTurnsFirstRowIsReportedWhenItIsAPrompt() throws {
        let p = hooks()
        func row() -> Any? { _ = p.take(); finish(p, "turn"); return p.take().first { $0.0 == "event" && string($0.1["kind"]) == "started" }?.1["row"] }
        XCTAssertNil(row())
        p.context.evaluateScript("rows = [{role: 'assistant', uuid: 'a', toolUses: []}, {role: 'user', uuid: 'u', text: 'go', toolUses: []}]")
        XCTAssertEqual(row() as? String, "u")
        p.context.evaluateScript("rows = [{role: 'user', uuid: 'u', text: '', toolResults: [{text: 'x'}]}]")
        XCTAssertNil(row())
        p.context.evaluateScript("rows = [{role: 'assistant', uuid: 'a'}]"); XCTAssertNil(row())
        p.context.evaluateScript("$.session.messages = async () => ({deny: 'no'})"); XCTAssertNil(row())
        p.context.evaluateScript("$.session.messages = async () => { throw new Error('no') }"); XCTAssertNil(row())
        XCTAssertEqual(p.failures, [])
    }
    #endif
}
