import XCTest
@testable import YmuxCore
import YmuxProtocol

/// The host API (docs/host-api.md): its contract, idempotent commands, and event
/// ordering over a connection that loses, repeats, reorders and cuts lines.
@MainActor final class HostServiceTests: XCTestCase {
    nonisolated(unsafe) private var roots: [URL] = []
    /// Pipes stay alive for the whole test: a connection's ends hold their pipe weakly, so a
    /// pipe nothing else holds went away mid-test under load and the client saw "disconnected" (#299).
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []
    override func tearDown() { for root in roots { try? FileManager.default.removeItem(at: root) }; roots = []; pipes = [] }

    private struct Setup { let c: Coordinator; let service: HostService; let lead: Session; let goal: Goal; let root: URL }
    private func fixture(root: URL? = nil) throws -> Setup {
        let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-" + UUID().uuidString)
        if !roots.contains(root) { roots.append(root) }
        let project = root.appendingPathComponent("projects/Alpha")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        if let goal = c.state.goals?.first(where: { $0.title == "Launch" }), let lead = c.state.sessions.first(where: { $0.manager }) {
            return Setup(c: c, service: HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), lead: lead, goal: goal, root: root)
        }
        var lead = Session(projectID: project.path, title: "Lead", workspace: project.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        let goal = try c.updateGoal(managerID: lead.id, args: ["title": "Launch", "project_ids": [project.path], "human_actions": ["Book Friday", "Approve the plan"]])
        try c.persist()
        return Setup(c: c, service: HostService(model: c, hostName: "test-host", ymuxVersion: "9.9.9"), lead: lead, goal: goal, root: root)
    }

    /// Sends raw lines and reads raw replies, to check the wire format itself.
    @MainActor private final class Raw {
        let pipe: MemoryPipe
        init(_ service: HostService, pipe: MemoryPipe = MemoryPipe()) { self.pipe = pipe; service.serve(pipe.host, caller: .human(via: "test")) }
        func send(_ line: String) { pipe.client.send(line) }
        func next() async -> Object? {
            guard let line = await pipe.client.receive() else { return nil }
            return try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object
        }
        func call(_ method: String, _ params: Object = [:], id: String = UUID().uuidString) async -> Object? {
            send(String(decoding: try! JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params]), as: UTF8.self))
            while let message = await next() { if message["id"] as? String == id { return message } }
            return nil
        }
    }

    private func result(_ raw: Raw, _ method: String, _ params: Object = [:]) async throws -> Object {
        let reply = await raw.call(method, params)
        return try XCTUnwrap(reply?["result"] as? Object, String(describing: reply))
    }
    /// Polls until the condition holds. The time limit only matters when it never does, so
    /// it's generous for a loaded machine running `swift test --parallel` (#299).
    private func eventually(_ what: String, seconds: Double = 15, _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if await condition() { return }; try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out waiting: " + what)
    }
    private func connected(_ s: Setup, pipe: MemoryPipe = MemoryPipe(), timeout: TimeInterval = 15, protocols: [Int] = [1]) async throws -> HostClient {
        pipes.append(pipe)
        s.service.serve(pipe.host, caller: .human(via: "test"))
        let client = HostClient(timeout: timeout)
        try await client.connect(pipe.client, protocols: protocols)
        return client
    }
    /// The client's cache equals what the host lists now.
    private func cacheMatches(_ client: HostClient, _ s: Setup) async -> Bool {
        // Through the wire, as the client got it: dates keep milliseconds.
        let wire = try! HostJSON.decoder().decode(HostAPI.GoalsList.self, from: HostJSON.encoder().encode(s.service.goalsList()))
        return await client.goals == Dictionary(uniqueKeysWithValues: wire.goals.map { ($0.id, $0) })
    }
    private func id() -> String { UUID().uuidString }

    // MARK: Contract

    func testHelloNegotiatesTheProtocolAndComesFirst() async throws {
        let s = try fixture(), raw = Raw(s.service)
        let early = await raw.call("goals.list")
        XCTAssertEqual((early?["error"] as? Object)?["code"] as? String, "hello_required")
        let old = await raw.call("hello", ["protocols": [99]])
        XCTAssertEqual((old?["error"] as? Object)?["code"] as? String, "unsupported_protocol")
        let hello = try await result(raw, "hello", ["protocols": [1, 99], "client": "test"])
        XCTAssertEqual(hello["protocol"] as? Int, 1); XCTAssertEqual(hello["hostName"] as? String, "test-host")
        XCTAssertEqual(hello["ymuxVersion"] as? String, "9.9.9"); XCTAssertEqual(hello["revision"] as? Int, 0)
        XCTAssertEqual(hello["hostID"] as? String, HostService(model: s.c, ymuxVersion: "x").hostID, "the host ID belongs to the data directory")
        XCTAssertNotEqual(hello["instanceID"] as? String, HostService(model: s.c, ymuxVersion: "x").instanceID)
        let unknown = await raw.call("goal.delete")
        XCTAssertEqual((unknown?["error"] as? Object)?["code"] as? String, "unknown_method")
        raw.send("not json")
        let line = await raw.next(); let malformed = try XCTUnwrap(line)
        XCTAssertEqual((malformed["error"] as? Object)?["code"] as? String, "bad_request"); XCTAssertNil(malformed["id"])
        let missing = await raw.call("goal.get", [:])
        XCTAssertEqual((missing?["error"] as? Object)?["code"] as? String, "bad_request")
        let none = await raw.call("goal.get", ["goalID": "nope"])
        XCTAssertEqual((none?["error"] as? Object)?["code"] as? String, "not_found")
    }

    private final class UsageSocket: RPCSocket {
        let replies = AsyncStream<Data>.makeStream()
        func send(_ text: String) async throws {
            let request = object(try JSONSerialization.jsonObject(with: Data(text.utf8)))
            guard let id = request["id"] as? Int else { return }
            var result = Object()
            if string(request["method"]) == "account/rateLimits/read" {
                result["rateLimits"] = ["primary": ["usedPercent": 71]]
            }
            replies.continuation.yield(Data(jsonText(["id": id, "result": result]).utf8))
        }
        func receive() async throws -> Data {
            var iterator = replies.stream.makeAsyncIterator()
            guard let data = await iterator.next() else { throw CancellationError() }
            return data
        }
        func close() { replies.continuation.finish() }
    }

    func testUsageLimitsCodexReusesConnectionAndDoesNotWaitForClaude() async throws {
        let s = try fixture(), socket = UsageSocket()
        let fake = s.root.appendingPathComponent("stand-in")
        try "#!/bin/sh\nprintf '❯ '\nread line\nsleep 1\necho 'Current session 80% left'\nread line\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        s.c.state.settings.claudeExecutable = fake.path
        s.c.state.settings.agyExecutable = s.root.appendingPathComponent("no-agy").path
        s.c.client.openSocket = { _ in socket }
        try await s.c.client.connect(endpoint: "ws://127.0.0.1:1", token: "fixture")
        defer { s.c.client.disconnect() }
        s.c.client.openSocket = { _ in XCTFail("Opened another Codex connection"); throw CancellationError() }
        s.c.setUsageLimits(true)
        await eventually("Codex reading") { s.c.usageLimits?.minimum == 29 }
        XCTAssertTrue(s.c.usageLimits?.refreshing == true)
        await eventually("PTY finished") { s.c.usageLimits?.refreshing == false }
        let baseline = s.c.usageLimits
        XCTAssertEqual(baseline?.providers.first(where: { $0.id == "claude" })?.windows.first?.remainingPercent, 80)
        s.c.pollUsageLimits(now: Date().addingTimeInterval(50))
        XCTAssertEqual(s.c.usageLimits, baseline)
        s.c.setUsageLimits(false)
    }

    func testUsageLimitsOffByDefaultAndLiveOnBothProtocols() async throws {
        let s = try fixture()
        let phone = try await connected(s)
        let mac = try await connected(s, protocols: [2])
        let raw = Raw(s.service)
        _ = try await result(raw, "hello", ["protocols": [2]])
        let initial = try await result(raw, "workspace.get")
        XCTAssertNil(initial["usageLimits"])
        XCTAssertNil(s.c.usageLimits)
        s.c.usageProbeOverride = { _ in XCTFail("Probed while disabled"); return [] }
        s.c.refreshUsageLimits()
        s.c.pollUsageLimits(now: .distantFuture)
        let denied = await raw.call("usage.limits.refresh")
        XCTAssertEqual(object(denied?["error"])["code"] as? String, "rejected")
        func options() async throws -> Object {
            let response = await s.c.executeTool(id: 1, params: ["threadId": "lead", "callId": id(), "tool": "ymux_list_models", "arguments": Object()])
            let text = string((response["contentItems"] as? [Object])?.first?["text"])
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, text)
        }
        let before = try await options()
        XCTAssertNotNil(before["models"])
        XCTAssertNil(before["usage_limits"])
        s.c.usageProbeOverride = { p in
            if p == .agy { throw YmuxError.message("Not installed") }
            return [.init(label: "5h", remainingPercent: 31, resetsAt: Date(timeIntervalSince1970: 1_800_000_000))]
        }
        try await mac.setUsageLimits(true)
        await eventually("phone got update") { await phone.snapshot().usageLimits?.minimum == 31 }
        await eventually("Mac got update") { await mac.workspace?.usageLimits?.minimum == 31 }
        let fields = object(try await options()["usage_limits"])
        XCTAssertEqual(object(fields["agy"])["error"] as? String, "Not installed")
        let codex = object(fields["codex"])
        XCTAssertNotNil(codex["updated_at"])
        let window = try XCTUnwrap((codex["windows"] as? [Object])?.first)
        XCTAssertEqual(window["remaining_percent"] as? Int, 31)
        XCTAssertEqual(window["resets_at"] as? String, "2027-01-15T08:00:00Z")
        s.c.usageProbeOverride = { _ in [.init(label: "Weekly", remainingPercent: 7)] }
        try await phone.refreshUsageLimits()
        await eventually("phone refresh reaches remote") { await mac.workspace?.usageLimits?.minimum == 7 }
        let newer = try await connected(s)
        let snapshot = await newer.snapshot()
        XCTAssertEqual(snapshot.usageLimits?.minimum, 7)
        try await mac.setUsageLimits(false)
        await eventually("phone clear") { await phone.snapshot().usageLimits == nil }
        await eventually("Mac clear") { await mac.workspace?.usageLimits == nil }
        let after = try await options()
        XCTAssertNil(after["usage_limits"])
    }

    func testGoalsListUsesTheSidebarsSummaries() async throws {
        let s = try fixture()
        // Some done goals: only the 20 most recently finished are listed.
        for k in 0..<22 {
            var done = Goal(managerID: s.lead.id, title: "Done \(k)"); done.status = "done"; done.completedAt = Date(timeIntervalSince1970: Double(1000 + k))
            s.c.state.goals?.append(done)
        }
        var other = Goal(managerID: s.lead.id, title: "Child"); other.parentGoalID = s.goal.id
        s.c.state.goals?.append(other)
        let list = s.service.goalsList()
        let p = s.c.projection
        XCTAssertEqual(list.goals.filter { $0.status == "done" }.count, 20)
        XCTAssertFalse(list.goals.contains { $0.title == "Done 0" || $0.title == "Done 1" }, "the oldest done goals are left out")
        XCTAssertEqual(list.goals.map(\.id), p.order.filter { id in list.goals.contains { $0.id == id } }, "sidebar order")
        let launch = try XCTUnwrap(list.goals.first { $0.id == s.goal.id })
        let summary = try XCTUnwrap(p.goals[s.goal.id])
        XCTAssertEqual(launch.phase, "needsYou"); XCTAssertEqual(launch.phaseTitle, summary.phase.title)
        XCTAssertEqual(launch.needsYouCount, summary.needsYouCount); XCTAssertEqual(launch.humanActions, ["Book Friday", "Approve the plan"])
        XCTAssertEqual(launch.projectName, "Alpha"); XCTAssertNil(launch.finishedAt)
        XCTAssertEqual(list.goals.first { $0.title == "Child" }?.parentID, s.goal.id)
        for goal in list.goals { XCTAssertEqual(goal.phase, HostService.name(p.goals[goal.id]!.phase)) }
        XCTAssertEqual(list.revision, 0)
    }

    func testGoalDetailDiscussionProjectsAndModels() async throws {
        let s = try fixture()
        let i = s.c.state.goals!.firstIndex { $0.id == s.goal.id }!
        s.c.state.goals?[i].ledgerEntries! += (0..<30).map { GoalLedgerEntry(author: "Lead", authorID: s.lead.id, kind: "message", body: "Post **\($0)**", createdAt: Date(timeIntervalSince1970: Double(2000 + $0))) }
        s.c.state.goals?[i].artifacts = [GoalArtifact(title: "Plan", url: "https://example.com/plan")]
        s.c.state.settings.modelCatalog = [ModelCapability(provider: .claude, model: "opus", name: "Opus", efforts: ["high"], defaultEffort: "high", isDefault: true)]
        let raw = Raw(s.service)
        _ = await raw.call("hello", ["protocols": [1]])
        let detail = try await result(raw, "goal.get", ["goalID": s.goal.id])
        let goal = try XCTUnwrap(detail["goal"] as? Object)
        XCTAssertEqual((goal["artifacts"] as? [Object])?.first?["url"] as? String, "https://example.com/plan")
        XCTAssertEqual(goal["workState"] as? String, s.c.goalWorkState(s.c.state.goals![i]).rawValue)
        XCTAssertEqual((goal["summary"] as? Object)?["title"] as? String, "Launch")

        let first = try await result(raw, "goal.discussion", ["goalID": s.goal.id, "limit": 10])
        let entries = try XCTUnwrap(first["entries"] as? [Object])
        XCTAssertEqual(entries.map { $0["markdown"] as? String }, (20..<30).reversed().map { "Post **\($0)**" }, "newest first, Markdown source")
        let total = s.c.goalLedger(s.goal.id).count
        XCTAssertEqual(first["total"] as? Int, total)
        let cursor = try XCTUnwrap(first["before"] as? String)
        let second = try await result(raw, "goal.discussion", ["goalID": s.goal.id, "before": cursor, "limit": 10])
        XCTAssertEqual((second["entries"] as? [Object])?.first?["markdown"] as? String, "Post **19**")
        let wrong = await raw.call("goal.discussion", ["goalID": s.goal.id, "before": "missing"])
        XCTAssertEqual((wrong?["error"] as? Object)?["code"] as? String, "bad_cursor")
        var page: Object? = first, seen: [String] = []
        while let p = page {
            seen += (p["entries"] as? [Object] ?? []).compactMap { $0["id"] as? String }
            guard let before = p["before"] as? String else { break }
            page = await raw.call("goal.discussion", ["goalID": s.goal.id, "before": before, "limit": 7])?["result"] as? Object
        }
        XCTAssertEqual(seen, s.c.goalLedger(s.goal.id).reversed().map(\.id), "paging back reaches every entry once")

        let projects = try await result(raw, "projects.list")
        XCTAssertEqual((projects["projects"] as? [Object])?.map { $0["name"] as? String }, ["Alpha"])
        let models = try await result(raw, "models.list")
        XCTAssertEqual((models["models"] as? [Object])?.map { $0["id"] as? String }, ["claude/opus/high"])
    }

    // MARK: Commands

    func testReplyIsIdempotentAndLeavesTheMacsDraft() async throws {
        let s = try fixture()
        try s.c.saveGoalLedgerDraft(s.goal.id, draft: GoalLedgerDraft(text: "Mac draft"))
        let raw = Raw(s.service); _ = await raw.call("hello", ["protocols": [1]])
        let request = id(), params: Object = ["goalID": s.goal.id, "text": "From the phone", "requestID": request]
        let first = try await result(raw, "goal.reply", params)
        XCTAssertEqual(first["outcome"] as? String, "sent"); XCTAssertEqual(first["duplicate"] as? Bool, false); XCTAssertEqual(first["entryID"] as? String, request)
        let again = try await result(raw, "goal.reply", params)
        XCTAssertEqual(again["duplicate"] as? Bool, true); XCTAssertEqual(again["entryID"] as? String, request)
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.body == "From the phone" }.count, 1)
        XCTAssertEqual(s.c.state.supervisorUpdates?.filter { $0.detail == "From the phone" }.count, 1)
        XCTAssertTrue(s.c.state.supervisorUpdates?.last?.isUserOrigin == true, "a human command keeps user-origin semantics")
        XCTAssertEqual(s.c.goalLedgerDraft(s.goal.id).text, "Mac draft", "a phone's reply doesn't clear the Mac's draft")
        let conflict = await raw.call("goal.completeAction", ["goalID": s.goal.id, "action": "Book Friday", "requestID": request])
        XCTAssertEqual((conflict?["error"] as? Object)?["code"] as? String, "request_conflict", "a request ID names one command")
        XCTAssertTrue(s.c.state.goals!.first { $0.id == s.goal.id }!.humanActions.contains("Book Friday"))
        let elsewhere = try s.c.updateGoal(managerID: s.lead.id, args: ["title": "Other"])
        let crossed = await raw.call("goal.reply", ["goalID": elsewhere.id, "text": "x", "requestID": request])
        XCTAssertEqual((crossed?["error"] as? Object)?["code"] as? String, "request_conflict")
        let bad = await raw.call("goal.reply", ["goalID": s.goal.id, "text": "x", "requestID": "not-a-uuid"])
        XCTAssertEqual((bad?["error"] as? Object)?["code"] as? String, "bad_request")
        let empty = await raw.call("goal.reply", ["goalID": s.goal.id, "text": "  ", "requestID": id()])
        XCTAssertEqual((empty?["error"] as? Object)?["code"] as? String, "rejected", "the coordinator's own validation")
    }

    func testARetryAfterALostResponsePostsOnce() async throws {
        let s = try fixture()
        // The first command response never arrives.
        let pipe = MemoryPipe(toClient: { line, _ in line.contains("\"outcome\":\"sent\"") && line.contains("\"duplicate\":false") ? .drop : .deliver }); pipes.append(pipe)
        let client = try await connected(s, pipe: pipe, timeout: 0.5)
        let request = id()
        await client.send(.reply(HostAPI.Reply(goalID: s.goal.id, text: "Only once", requestID: request)))
        let outcome = await client.outcomes[request]
        guard case .done(let result) = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertTrue(result.duplicate, "the retry found the first request's entry")
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.body == "Only once" }.count, 1)
        let queued = await client.queue
        XCTAssertTrue(queued.isEmpty)
    }

    func testARetryAfterAHostRestartPostsOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-" + UUID().uuidString)
        let request = id(), create = id()
        var goalID = ""
        do {
            let s = try fixture(root: root); goalID = s.goal.id
            _ = try s.service.reply(HostAPI.Reply(goalID: goalID, text: "Before restart", requestID: request))
            _ = try s.service.create(HostAPI.NewGoal(title: "From the phone", requestID: create))
            s.c.flushSaves()
        }
        let s = try fixture(root: root)
        let again = try s.service.reply(HostAPI.Reply(goalID: goalID, text: "Before restart", requestID: request))
        XCTAssertTrue(again.duplicate); XCTAssertEqual(again.entryID, request)
        XCTAssertEqual(s.c.goalLedger(goalID).filter { $0.body == "Before restart" }.count, 1)
        let created = try s.service.create(HostAPI.NewGoal(title: "From the phone", requestID: create))
        XCTAssertTrue(created.duplicate)
        XCTAssertEqual(s.c.state.goals?.filter { $0.title == "From the phone" }.count, 1)
    }

    func testAnActionThatClosedStillGetsTheReplyAndCompletionSaysItsGone() throws {
        let s = try fixture()
        let replied = try s.service.replyToAction(HostAPI.ActionReply(goalID: s.goal.id, action: "Book Friday", text: "Saturday", requestID: id()))
        XCTAssertEqual(replied.outcome, "replied")
        XCTAssertEqual(s.c.goalLedger(s.goal.id).last?.quotedAction, "Book Friday")
        // A second device answers the same action after it closed.
        let lateID = id()
        let late = try s.service.replyToAction(HostAPI.ActionReply(goalID: s.goal.id, action: "Book Friday", text: "Or Sunday", requestID: lateID))
        XCTAssertEqual(late.outcome, "sent_as_message")
        let lateAgain = try s.service.replyToAction(HostAPI.ActionReply(goalID: s.goal.id, action: "Book Friday", text: "Or Sunday", requestID: lateID))
        XCTAssertEqual(lateAgain.outcome, "sent_as_message"); XCTAssertTrue(lateAgain.duplicate)
        let body = try XCTUnwrap(s.c.goalLedger(s.goal.id).last?.body)
        XCTAssertTrue(body.contains("> Book Friday") && body.hasSuffix("Or Sunday"), body)
        XCTAssertTrue(s.c.state.supervisorUpdates?.last?.detail.contains("Or Sunday") == true, "the lead gets it")

        let gone = try s.service.completeAction(HostAPI.ActionCompletion(goalID: s.goal.id, action: "Book Friday", requestID: id()))
        XCTAssertEqual(gone.outcome, "action_gone"); XCTAssertNil(gone.entryID)
        let request = id()
        let completed = try s.service.completeAction(HostAPI.ActionCompletion(goalID: s.goal.id, action: "Approve the plan", requestID: request))
        XCTAssertEqual(completed.outcome, "completed")
        let repeated = try s.service.completeAction(HostAPI.ActionCompletion(goalID: s.goal.id, action: "Approve the plan", requestID: request))
        XCTAssertEqual(repeated.outcome, "completed"); XCTAssertTrue(repeated.duplicate)
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.kind == "completion" }.count, 1)
    }

    func testAgyHostOffersModelsAndAcceptsGoalsAndReplies() async throws {
        let s = try fixture()
        let agy = ModelChoice(provider: .agy, model: "gemini-helium", effort: "low")
        s.c.agyConfigDirectory = s.root.appendingPathComponent("config")
        s.c.state.settings.agyExecutable = "/bin/sh"
        s.c.state.settings.modelCatalog = try AgyCatalog.parse("gemini-helium-low\tL")
        s.c.state.settings.allowedModels = [agy]; s.c.state.settings.defaultModel = agy
        s.c.state.sessions[0].modelChoice = agy
        let raw = Raw(s.service); _ = await raw.call("hello", ["protocols": [1]])
        let list = try await result(raw, "models.list")
        XCTAssertTrue((list["models"] as? [Object])?.contains { $0["id"] as? String == agy.id } == true)
        for choice in [nil, agy.id] {
            let created = try s.service.create(.init(title: "Another", model: choice, requestID: id()))
            XCTAssertEqual(created.outcome, "created")
            XCTAssertEqual(s.c.state.goals?.first { $0.id == created.goalID }?.ownerModelChoice ?? s.c.defaultModelChoice, agy)
        }
        _ = try s.service.reply(.init(goalID: s.goal.id, text: "hello", requestID: id()))
        _ = try s.service.replyToAction(.init(goalID: s.goal.id, action: "Book Friday", text: "hello", requestID: id()))
        XCTAssertEqual(try s.service.completeAction(.init(goalID: s.goal.id, action: "Approve the plan", requestID: id())).outcome, "completed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.c.agyConfigDirectory.path))
    }

    func testCreateGoalTakesTheSheetsPathWithoutItsDraft() throws {
        let s = try fixture()
        var draft = NewGoalDraft(); draft.title = "Mac draft"; s.c.stageNewGoalDraft(draft)
        let request = id()
        let created = try s.service.create(HostAPI.NewGoal(title: "Idea", detail: "From bed", projectIDs: [s.c.projects[0].id], requestID: request))
        XCTAssertEqual(created.goalID, request)
        let goal = try XCTUnwrap(s.c.state.goals?.first { $0.id == request })
        XCTAssertEqual(goal.automaticOwner, true); XCTAssertEqual(goal.projectIDs, [s.c.projects[0].id]); XCTAssertEqual(goal.reviewState, "pending")
        XCTAssertEqual(s.c.newGoalDraft(), draft, "the Mac's New goal draft stays")
        XCTAssertTrue(try s.service.create(HostAPI.NewGoal(title: "Idea", requestID: request)).duplicate)
        XCTAssertThrowsError(try s.service.create(HostAPI.NewGoal(title: "Different", requestID: request))) { XCTAssertEqual(($0 as? HostAPI.Failure)?.code, "request_conflict") }
        XCTAssertThrowsError(try s.service.create(HostAPI.NewGoal(title: "Idea", model: "nope/model/x", requestID: id())))
        XCTAssertEqual(s.c.state.goals?.filter { $0.title == "Idea" }.count, 1)
    }

    func testMarkSeenClearsTheUnreadDot() async throws {
        let s = try fixture()
        let i = s.c.state.goals!.firstIndex { $0.id == s.goal.id }!
        s.c.state.goals?[i].unseenUpdateAt = Date()
        XCTAssertTrue(s.service.goalsList().goals.first { $0.id == s.goal.id }!.unseen)
        let raw = Raw(s.service); _ = await raw.call("hello", ["protocols": [1]])
        let result = try await result(raw, "goal.markSeen", ["goalID": s.goal.id])
        XCTAssertEqual(result["outcome"] as? String, "seen")
        XCTAssertFalse(s.service.goalsList().goals.first { $0.id == s.goal.id }!.unseen)
    }

    // MARK: Events and ordering

    func testEventsAreCoalescedNumberedAndKeepTheCacheCurrent() async throws {
        let s = try fixture()
        let client = try await connected(s)
        try await client.watch(s.goal.id)
        let start = await client.revision
        for k in 0..<30 { try s.c.renameGoal(s.goal.id, title: "Launch \(k)", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision) }
        _ = try s.service.reply(HostAPI.Reply(goalID: s.goal.id, text: "Hello from the phone", requestID: id()))
        await eventually("cache catches up") { await self.cacheMatches(client, s) }
        await eventually("discussion appended") { await client.discussions[s.goal.id]?.entries.first?.markdown == "Hello from the phone" }
        let end = await client.revision
        XCTAssertLessThanOrEqual(end - start, 6, "31 changes in one burst are a batch or two (a goals.changed and a discussion event each), not 31 events")
        let fetches = await client.fetches
        XCTAssertEqual(fetches, 1, "no gaps on a good connection")
        XCTAssertEqual(s.service.revision, end)
    }

    func testChangesAroundSubscribeAndFetchAreNeverLost() async throws {
        let s = try fixture()
        for round in 0..<5 {
            // The host keeps changing while the client subscribes and fetches.
            let writer = Task { @MainActor in
                for k in 0..<20 {
                    if let g = s.c.state.goals?.first(where: { $0.id == s.goal.id }) { try? s.c.renameGoal(g.id, title: "Round \(round) step \(k)", expectedRevision: g.revision) }
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
            }
            let pipe = MemoryPipe(toClient: { _, index in index % 3 == 0 ? .delay(0.005) : .deliver }); pipes.append(pipe)
            let client = try await connected(s, pipe: pipe)
            await writer.value
            await eventually("cache matches after round \(round)") { await self.cacheMatches(client, s) }
            await client.disconnect()
        }
    }

    func testALostEventIsNoticedAndRepairedByRefetching() async throws {
        let s = try fixture()
        let pipe = MemoryPipe(); pipes.append(pipe)
        let client = try await connected(s, pipe: pipe)
        // Lose the next event toward the client.
        pipe.setPolicy(toHost: nil, toClient: { line, _ in line.contains("\"event\":\"goals.changed\"") && !line.contains("Second") ? .drop : .deliver })
        try s.c.renameGoal(s.goal.id, title: "First", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision)
        await eventually("first batch sent") { s.service.revision >= 1 }
        try s.c.renameGoal(s.goal.id, title: "Second", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision)
        await eventually("refetched after the gap") { await client.fetches >= 2 }
        await eventually("cache matches") { await self.cacheMatches(client, s) }
        let title = await client.goals[s.goal.id]?.title
        XCTAssertEqual(title, "Second")
    }

    func testRepeatedAndReorderedEventsLeaveTheCacheRight() async throws {
        let s = try fixture()
        let pipe = MemoryPipe(); pipes.append(pipe)
        let client = try await connected(s, pipe: pipe)
        pipe.setPolicy(toHost: nil, toClient: { line, index in
            guard line.contains("\"event\"") else { return .deliver }
            return index % 2 == 0 ? .duplicate : .holdForNext
        })
        for k in 0..<12 {
            let before = s.service.revision
            try s.c.renameGoal(s.goal.id, title: "Step \(k)", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision)
            await eventually("batch \(k)") { s.service.revision > before }
        }
        pipe.setPolicy(toHost: nil, toClient: nil)
        try s.c.renameGoal(s.goal.id, title: "Final", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision)
        await eventually("cache matches") { await self.cacheMatches(client, s) }
        let title = await client.goals[s.goal.id]?.title
        XCTAssertEqual(title, "Final")
    }

    func testCommandsWrittenOfflineAreSentOnceOnReconnect() async throws {
        let s = try fixture()
        let first = MemoryPipe(); pipes.append(first)
        let client = try await connected(s, pipe: first)
        first.cut()
        await eventually("disconnected") { await !client.connected }
        let reply = id(), complete = id()
        await client.send(.reply(HostAPI.Reply(goalID: s.goal.id, text: "Written on the train", requestID: reply)))
        await client.send(.completeAction(HostAPI.ActionCompletion(goalID: s.goal.id, action: "Book Friday", requestID: complete)))
        let queued = await client.queue.count
        XCTAssertEqual(queued, 2)
        XCTAssertFalse(s.c.goalLedger(s.goal.id).contains { $0.body == "Written on the train" })
        // The next connection cuts right after the reply's response leaves the host.
        let second = MemoryPipe(toClient: { line, _ in line.contains("\"entryID\":\"\(reply)\"") && line.contains("\"duplicate\":false") ? .cut : .deliver }); pipes.append(second)
        s.service.serve(second.host, caller: .human(via: "test"))
        try? await client.connect(second.client)
        await eventually("second connection broke") { await !client.connected }
        let third = MemoryPipe(); pipes.append(third)
        s.service.serve(third.host, caller: .human(via: "test"))
        try await client.connect(third.client)
        await eventually("queue sent") { await client.queue.isEmpty }
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.body == "Written on the train" }.count, 1)
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.kind == "completion" }.count, 1)
        let outcome = await client.outcomes[reply]
        guard case .done(let result) = outcome else { return XCTFail("\(String(describing: outcome))") }
        XCTAssertTrue(result.duplicate, "the reply reached the host before the cut; the resend found it")
    }

    func testEditsAndDeletesReachAWatchingClient() async throws {
        let s = try fixture()
        _ = try s.service.reply(HostAPI.Reply(goalID: s.goal.id, text: "First words", requestID: id()))
        let client = try await connected(s)
        try await client.watch(s.goal.id)
        let entry = try XCTUnwrap(s.c.goalLedger(s.goal.id).last)
        try s.c.editGoalLedgerComment(s.goal.id, entryID: entry.id, text: "Better words", expectedRevision: entry.revision ?? 0)
        await eventually("edit arrives") { await client.discussions[s.goal.id]?.entries.first { $0.id == entry.id }?.markdown == "Better words" }
        let edited = try XCTUnwrap(s.c.goalLedger(s.goal.id).last)
        try s.c.deleteGoalLedgerComment(s.goal.id, entryID: entry.id, expectedRevision: edited.revision ?? 0)
        await eventually("delete arrives") { await client.discussions[s.goal.id]?.entries.first { $0.id == entry.id }?.deletedAt != nil }
        let fetches = await client.fetches
        XCTAssertEqual(fetches, 1)
    }

    func testDescriptionEditsReachAWatchingClient() async throws {
        let s = try fixture()
        let phone = try await connected(s)
        let remoteMac = try await connected(s, protocols: [2, 1])
        try await phone.watch(s.goal.id)
        try await remoteMac.watch(s.goal.id)
        let original = try XCTUnwrap(s.c.goalLedger(s.goal.id).first)
        let detail = "Bring the launch checklist."
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": s.goal.id, "expected_revision": s.goal.revision,
                                                            "detail": detail, "ledger_message": "The plan changed."])
        for client in [phone, remoteMac] {
            await eventually("description edit arrives") {
                let card = await client.discussions[s.goal.id]?.entries.first { $0.id == original.id }
                return card?.markdown == detail && card?.editedAt != nil && card?.revision == 1
            }
            let fetches = await client.fetches
            XCTAssertEqual(fetches, 1)
        }
    }

    func testMessageLinkLoadsPastThePhonesNewestPage() async throws {
        let s = try fixture(), pipe = MemoryPipe()
        let original = try XCTUnwrap(s.c.goalLedger(s.goal.id).first)
        var goal = s.goal
        for n in 0..<56 {
            goal = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision,
                                                                  "ledger_message": "Check \(n)"])
        }
        let phone = try await connected(s, pipe: pipe)
        try await phone.watch(goal.id)
        let newest = await phone.discussions[goal.id]
        XCTAssertNotNil(newest?.before)
        let found = await phone.loadThrough(original.id, in: goal.id)
        XCTAssertTrue(found)
        let missing = await phone.loadThrough(UUID().uuidString, in: goal.id)
        XCTAssertFalse(missing)
        let all = await phone.discussions[goal.id]
        XCTAssertNil(all?.before)
        XCTAssertEqual(all?.entries.last?.id, original.id)
    }

    func testReconnectingPhoneRefreshesTheDescriptionInAnOlderCachedPage() async throws {
        let s = try fixture(), first = MemoryPipe()
        var goal = s.goal
        for n in 0..<24 {
            goal = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision,
                                                                  "ledger_message": "Post \(n)"])
        }
        let phone = try await connected(s, pipe: first)
        try await phone.watch(goal.id)
        let original = try XCTUnwrap(s.c.goalLedger(goal.id).first)
        let newest = await phone.discussions[goal.id]
        XCTAssertFalse(newest?.entries.contains { $0.id == original.id } ?? true)
        let loaded = try await phone.loadOlder(goal.id)
        XCTAssertTrue(loaded)
        let cached = await phone.discussions[goal.id]?.entries.last
        XCTAssertEqual(cached?.markdown, original.body)

        first.cut()
        await eventually("phone disconnects") { await !phone.connected }
        _ = try s.c.updateGoal(managerID: s.lead.id, args: ["goal_id": goal.id, "expected_revision": goal.revision,
                                                            "detail": "Revised while the phone was offline.", "ledger_message": "Revised the plan."])
        let second = MemoryPipe()
        pipes.append(second)
        s.service.serve(second.host, caller: .human(via: "test"))
        try await phone.connect(second.client)
        let refreshed = await phone.discussions[goal.id]?.entries.last
        XCTAssertEqual(refreshed?.id, original.id)
        XCTAssertEqual(refreshed?.markdown, "Revised while the phone was offline.")
        XCTAssertNotNil(refreshed?.editedAt)
    }

    func testTheCacheAndQueueSurviveARestartOfTheClient() async throws {
        let s = try fixture()
        let pipe = MemoryPipe(); pipes.append(pipe)
        let client = try await connected(s, pipe: pipe)
        try await client.watch(s.goal.id)
        pipe.cut()
        await eventually("offline") { await !client.connected }
        let queued = HostClient.Command.reply(HostAPI.Reply(goalID: s.goal.id, text: "Draft one", requestID: id()))
        await client.send(queued)
        // Edited before it's sent: it keeps its request ID and place.
        guard case .reply(var reply) = queued else { return XCTFail() }
        reply.text = "Draft two"
        try await client.edit(.reply(reply))
        let doomed = HostClient.Command.reply(HostAPI.Reply(goalID: s.goal.id, text: "Never mind", requestID: id()))
        await client.send(doomed)
        try await client.remove(doomed.requestID)
        // The app saves and later restores the client.
        let saved = try HostJSON.encoder().encode(await client.snapshot())
        let restored = HostClient(restoring: try HostJSON.decoder().decode(HostClient.Snapshot.self, from: saved))
        let cachedTitle = await restored.goals[s.goal.id]?.title, cachedEntries = await restored.discussions[s.goal.id]?.entries.count
        XCTAssertEqual(cachedTitle, "Launch", "opens offline with the last goal list")
        XCTAssertEqual(cachedEntries, s.c.goalLedger(s.goal.id).count)
        let restoredQueue = await restored.queue
        XCTAssertEqual(restoredQueue.map(\.requestID), [queued.requestID])
        let next = MemoryPipe(); pipes.append(next)
        s.service.serve(next.host, caller: .human(via: "test"))
        try await restored.connect(next.client)
        await eventually("sent") { await restored.queue.isEmpty }
        XCTAssertEqual(s.c.goalLedger(s.goal.id).filter { $0.body == "Draft two" }.count, 1)
        XCTAssertFalse(s.c.goalLedger(s.goal.id).contains { $0.body == "Draft one" || $0.body == "Never mind" })
    }

    // MARK: Cost

    func testWhileTheUserTypesTheHostAddsNoProjectionRebuild() async throws {
        let s = try fixture()
        let client = try await connected(s)
        let raw = Raw(s.service); _ = await raw.call("hello", ["protocols": [1]])
        // Type for about a second (a key every 50 ms), like the sidebar's #121 deferral expects.
        let typing = Task { @MainActor in for _ in 0..<20 { s.c.viewRefresh.keyPressed(); try? await Task.sleep(nanoseconds: 50_000_000) } }
        try? await Task.sleep(nanoseconds: 60_000_000)
        let rebuilds = s.c.projection.rebuilds, revision = s.service.revision
        try s.c.renameGoal(s.goal.id, title: "Renamed while typing", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision)
        let read = Task { @MainActor in await raw.call("goals.list") }
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(s.c.viewRefresh.typing)
        XCTAssertEqual(s.c.projection.rebuilds, rebuilds, "neither the read nor a batch rebuilt the projection mid-typing")
        XCTAssertEqual(s.service.revision, revision, "events wait too")
        await typing.value
        let answer = await read.value; let list = try XCTUnwrap(answer?["result"] as? Object)
        XCTAssertTrue((list["goals"] as? [Object])?.contains { $0["title"] as? String == "Renamed while typing" } == true, "the read answers once typing pauses, with the change")
        await eventually("event after the pause") { await client.goals[s.goal.id]?.title == "Renamed while typing" }
        XCTAssertLessThanOrEqual(s.c.projection.rebuilds, rebuilds + 2)
    }


    func testNoSubscriberMeansNoWork() async throws {
        let s = try fixture()
        for k in 0..<20 { try s.c.renameGoal(s.goal.id, title: "No one listens \(k)", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(s.service.batchDurations.isEmpty); XCTAssertEqual(s.service.revision, 0)
        let pipe = MemoryPipe(); pipes.append(pipe)
        let client = try await connected(s, pipe: pipe)
        try s.c.renameGoal(s.goal.id, title: "Someone listens", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision)
        await eventually("one batch") { s.service.revision >= 1 }
        pipe.cut()
        await eventually("subscriber gone") { s.service.subscriberCount == 0 }
        _ = client
        let batches = s.service.batchDurations.count
        for k in 0..<20 { try s.c.renameGoal(s.goal.id, title: "Gone \(k)", expectedRevision: s.c.state.goals!.first { $0.id == s.goal.id }!.revision) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(s.service.batchDurations.count, batches, "the last subscriber leaving stops all work")
    }

    /// Main-actor time per event batch with one subscriber on the perf probe's
    /// workspace (100 padding goals, 50 workers, a 10,000-entry discussion).
    func testBatchCostOnThePerfFixture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-host-perf-" + UUID().uuidString); roots.append(root)
        let project = root.appendingPathComponent("projects/Perf project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
        let goal = try PerfFixture.populate(c, project: project)
        let service = HostService(model: c, ymuxVersion: "bench")
        service.batchInterval = 0
        let pipe = MemoryPipe(), raw = Raw(service, pipe: pipe)
        _ = await raw.call("hello", ["protocols": [1]]); _ = await raw.call("subscribe")
        let drain = Task { while await pipe.client.receive() != nil {} }
        let workers = c.state.sessions.filter { $0.goalID == goal.id }.map(\.id)
        // On the Mac the sidebar projection rebuilds before each frame anyway, so a batch
        // finds it current; time that rebuild separately from the host's own work.
        func measure(_ name: String, _ change: (Int) throws -> Void) async rethrows -> [Double] {
            var times: [Double] = [], rebuilds: [Double] = []
            for k in 0..<60 {
                try change(k)
                let start = ProcessInfo.processInfo.systemUptime
                c.projection.applyIfStale()
                rebuilds.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
                service.batch()
                times.append(service.batchDurations.last! * 1000)
                await service.flush()
            }
            let q = times.sorted(), r = rebuilds.sorted()
            func pct(_ v: [Double], _ p: Double) -> Double { v[min(v.count - 1, Int(Double(v.count) * p))] }
            print(String(format: "HOSTBENCH %@: host batch p50=%.2f p95=%.2f max=%.2f ms; projection rebuild (paid by the sidebar anyway) p50=%.2f max=%.2f ms",
                         name, pct(q, 0.5), pct(q, 0.95), q.last!, pct(r, 0.5), r.last!))
            return q
        }
        let status = try await measure("worker status change") { k in
            let j = c.state.sessions.firstIndex { $0.id == workers[k % workers.count] }!
            c.state.sessions[j].activity = k % 2 == 0 ? "Running" : "Idle"; c.state.sessions[j].activeTurn = k % 2 == 0 ? "turn-\(k)" : nil
        }
        let post = try await measure("discussion post") { k in
            _ = try c.updateGoal(managerID: c.state.goals!.first { $0.id == goal.id }!.managerID, args: ["goal_id": goal.id, "expected_revision": c.state.goals!.first { $0.id == goal.id }!.revision, "ledger_message": "Bench post \(k)"])
        }
        let idle = await measure("no change") { _ in }
        drain.cancel(); pipe.cut()
        // Generous bounds for slow CI machines; the printed numbers are the measurement.
        for q in [status, post, idle] { XCTAssertLessThan(q[q.count / 2], 20) }
    }
}
