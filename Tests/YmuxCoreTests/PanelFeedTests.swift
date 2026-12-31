import XCTest
import YmuxProtocol
@testable import YmuxCore

/// Agents using Chat UI on another host: what changed in a feed instead of all of it, the switch, the default, and the phone's view.
@MainActor final class PanelFeedTests: XCTestCase {
    func testCodexEnvelopeAndSeparateLiveStartAndCompletion() async throws {
        let f = try HibernationFixture()
        defer { f.tearDown() }
        let c = f.c, id = f.worker
        let feed = SessionFeed(sessionID: id, threadID: "t")
        c.sessionFeeds[id] = feed
        feed.held = []
        let item: Object = ["type": "commandExecution", "id": "cmd", "command": "pwd"]
        func replay(_ entry: Object) throws -> AgentFeedItem {
            try XCTUnwrap(c.codexFeedItems(Coordinator.codexFeedEntry(entry), feed: feed).first)
        }
        let missing = try replay(["item": item])
        XCTAssertFalse(missing.hasKnownTimestamp)
        XCTAssertNil(missing.durationMs)
        let row = try replay(["item": item, "startedAtMs": 10_250, "completedAtMs": 12_000, "turnId": "t"])
        XCTAssertEqual(row.timestamp, Date(timeIntervalSince1970: 10.25))
        XCTAssertEqual(row.durationMs, 1750)
        var inner = item
        inner["startedAtMs"] = 2000
        inner["completedAtMs"] = 5000
        inner["durationMs"] = 1200
        let wrapped = try replay(["item": inner, "startedAtMs": NSNull()])
        XCTAssertEqual(wrapped.timestamp, Date(timeIntervalSince1970: 2))
        XCTAssertEqual(wrapped.durationMs, 1200)
        XCTAssertEqual(wrapped.completedAt, Date(timeIntervalSince1970: 5))
        feed.upsert(missing)
        feed.upsert(row)
        XCTAssertTrue(feed.items[0].hasKnownTimestamp)
        XCTAssertEqual(feed.items[0].timestamp, row.timestamp)
        let empty: Object = ["id": "r", "type": "reasoning", "summary": [String]()]
        let final: Object = ["id": "r", "type": "reasoning", "summary": ["Check."]]
        c.noteCodexFeed(id, "item/started", ["item": empty, "startedAtMs": 21_000])
        c.noteCodexFeed(id, "item/completed", ["item": final, "completedAtMs": 22_234])
        c.finishFeedHistory(feed, items: nil)
        XCTAssertEqual(feed.items.last?.timestamp, Date(timeIntervalSince1970: 21))
        XCTAssertEqual(feed.items.last?.durationMs, 1234)
        XCTAssertTrue(feed.codexStarts.isEmpty)
        c.noteCodexFeed(id, "item/started", ["item": ["id": "a", "type": "agentMessage"], "startedAtMs": 23_000])
        c.noteCodexFeed(id, "item/agentMessage/delta", ["itemId": "a", "delta": "Ok"])
        XCTAssertEqual(feed.items.last?.timestamp, Date(timeIntervalSince1970: 23))
    }

    func testClaudeHistoryUsesWireClockAndLeavesMissingDatesUnknown() throws {
        let history = SessionFeed(sessionID: "s", threadID: "t")
        history.held = []
        let use: Object = ["type": "tool_use", "id": "tool", "name": "Bash", "input": ["command": "pwd"]]
        history.addClaudeRow(["type": "assistant", "timestamp": "2026-12-01T10:00:01Z",
                              "message": ["id": "m", "content": [use]] as Object])
        let result: Object = ["type": "tool_result", "tool_use_id": "tool", "content": "/tmp"]
        history.addClaudeRow(["type": "user", "timestamp": "2026-12-01T10:00:02.500Z", "message": ["content": [result]]])
        history.addClaudeRow(["type": "user", "uuid": "u", "message": ["content": "Hello"]])
        XCTAssertEqual(history.items.first?.timestamp, try Date("2026-12-01T10:00:01Z", strategy: .iso8601))
        XCTAssertEqual(history.items.first?.durationMs, 1500)
        XCTAssertEqual(history.items.last?.timestampKnown, false)
    }

    func testPiExecutionTimeAndHistoryResultWithoutInventingDuration() throws {
        let feed = SessionFeed(sessionID: "s", threadID: "t")
        let part: Object = ["type": "toolCall", "id": "a", "name": "bash", "arguments": ["command": "pwd"]]
        let message: Object = ["role": "assistant", "timestamp": 1000, "content": [part]]
        feed.addPiMessage(message)
        feed.startPiCall("bash", id: "a", input: [:], at: Date(timeIntervalSince1970: 69))
        XCTAssertEqual(feed.items.count, 1)
        XCTAssertEqual(feed.items.first?.timestamp, Date(timeIntervalSince1970: 69))
        XCTAssertTrue(feed.items[0].hasKnownTimestamp)

        let history = SessionFeed(sessionID: "s", threadID: "t")
        history.held = []
        history.addPiMessage(message)
        history.addPiMessage(["role": "toolResult", "toolCallId": "a", "timestamp": 71_000])
        XCTAssertFalse(history.items[0].hasKnownTimestamp)
        XCTAssertEqual(history.items[0].completedAt, Date(timeIntervalSince1970: 71))
        XCTAssertNil(history.items[0].durationMs)
    }

    private func item(_ id: Int, _ text: String = "") -> AgentFeedItem { AgentFeedItem(id: "i\(id)", kind: .assistant, text: text, timestamp: Date(timeIntervalSince1970: Double(id))) }
    private func wait(_ what: String = "condition", _ condition: @escaping () async throws -> Bool) async throws {
        for _ in 0..<500 { if try await condition() { return }; try await Task.sleep(nanoseconds: 20_000_000) }
        XCTFail("Timed out: " + what)
    }

    /// Whatever happens to a feed, a client that follows its changes has the same.
    func testChangesAddUpToTheFeed() throws {
        var random = SystemRandomNumberGenerator(), full = 0, changes = 0
        for _ in 0..<60 {
            let log = HostFeedLog(), mac = LiveOutput()
            var state = AgentFeedState(), next = 0, phone: HostAPI.SessionFeedSnapshot?
            _ = mac.applyRemoteFeed(log.whole("s", state), epoch: 1)
            for step in 0..<80 {
                switch Int.random(in: 0..<20, using: &random) {
                case 0: state.items = []
                case 1: state.items.shuffle(using: &random)
                case 2...4: state.items.removeFirst(min(state.items.count, 2))
                case 5...10 where !state.items.isEmpty: state.items[Int.random(in: 0..<state.items.count, using: &random)].text += "x"
                case 11: state.activeStatus = "Step \(step)"
                default: for _ in 0..<Int.random(in: 1...3, using: &random) { next += 1; state.items.append(item(next)) }
                }
                state.revision += 1
                let change = log.note("s", state)
                if change.base == nil { full += 1 } else { changes += 1 }
                XCTAssertTrue(mac.applyRemoteFeed(change, epoch: 1))
                XCTAssertEqual(mac.feedState(for: "s"), state)
                // The phone asks now and then, and has the last few.
                guard Bool.random(using: &random) else { continue }
                var answer = log.recent("s", state, window: 6, stream: phone?.stream, after: phone?.revision)
                answer.items = try XCTUnwrap(answer.items(changing: phone?.items ?? [])); answer.base = nil
                XCTAssertEqual(answer.items, Array(state.items.suffix(6))); XCTAssertEqual(answer.earlier ?? 0, max(0, state.items.count - 6))
                phone = answer
            }
        }
        XCTAssertGreaterThan(changes, full * 3, "Most of it goes as changes")
    }
    func testAChangeOfSomethingElseIsRefused() {
        let live = LiveOutput(), log = HostFeedLog()
        var state = AgentFeedState(revision: 1, items: [item(1)]); live.applyRemoteFeed(log.whole("s", state), epoch: 1)
        state.revision = 2; state.items.append(item(2)); let missed = log.note("s", state)
        state.revision = 3; state.items.append(item(3)); let change = log.note("s", state)
        XCTAssertFalse(live.applyRemoteFeed(change, epoch: 1), "It missed one"); XCTAssertEqual(live.feedState(for: "s").items.count, 1)
        XCTAssertFalse(live.applyRemoteFeed(missed, epoch: 2), "Another connection")
        XCTAssertTrue(live.applyRemoteFeed(missed, epoch: 1)); XCTAssertTrue(live.applyRemoteFeed(change, epoch: 1)); XCTAssertEqual(live.feedState(for: "s"), state)
        XCTAssertTrue(live.applyRemoteFeed(missed, epoch: 1), "Old news"); XCTAssertEqual(live.feedState(for: "s"), state)
    }

    @MainActor private struct Hosted { let f: HibernationFixture, service: HostService, remote: RemoteHost; var c: Coordinator { f.c } }
    private func hosted(withholding: Set<String> = []) async throws -> Hosted {
        let f = try HibernationFixture(), service = HostService(model: f.c, hostName: "remote-box", ymuxVersion: "test")
        service.withheldFeatures = withholding
        let remote = RemoteHost(config: RemoteHostConfig(id: "r1", name: "remote-box", command: "fixture"), cacheDirectory: nil, baseSettings: { Settings() }, connector: { _ in
            let pipe = MemoryPipe()
            Task { @MainActor in service.serve(pipe.host, caller: .human(via: "test")) }
            return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
        })
        addTeardownBlock { @MainActor in remote.stop(); f.c.claudeTransport?.stop(); f.tearDown() }
        remote.start()
        try await wait("connected") { remote.link == .connected && remote.view.session(f.worker) != nil }
        return Hosted(f: f, service: service, remote: remote)
    }
    /// The worker in the panel, with a feed as its CLI's events would make it.
    private func openPanel(_ h: Hosted) -> SessionFeed {
        let id = h.f.worker, at = h.f.index(id)
        h.c.state.sessions[at].headless = true
        let feed = SessionFeed(sessionID: id, threadID: h.c.state.sessions[at].threadID); h.c.sessionFeeds[id] = feed
        h.c.feed(id) { $0.upsert(AgentFeedItem(id: "u", kind: .user, text: "Build the fence")) }
        return feed
    }

    /// Times lose their last digits on the way.
    private func same(_ h: Hosted, _ id: String) -> Bool {
        let there = h.remote.liveOutput.feedState(for: id), here = h.c.liveOutput.feedState(for: id)
        return there.revision == here.revision && there.activeStatus == here.activeStatus && there.items.map(\.id) == here.items.map(\.id) && there.items.map(\.text) == here.items.map(\.text)
    }
    func testToolDetailsResolvedOnDemandForBothTabs() async throws {
        let h = try await hosted(), id = h.f.worker
        let feed = openPanel(h), log = h.c.ledger(id)
        log.record(.init(id: "1", turnID: "a", prompt: 10, output: 1))
        log.record(.init(id: "2", turnID: "b", prompt: 20, output: 2))
        log.tool("r", "read_file")
        log.tool("m", "call_mcp_tool")
        log.tool("gone", "read_file")
        log.record(.init(id: "3", turnID: "b", prompt: 802, output: 2))
        var read = AgentFeedItem(id: "r", kind: .tool, text: "read_file", title: "Read SKILL.md", subtitle: "/a/SKILL.md", output: "preview")
        read.argumentBytes = 52
        read.outputBytes = 18200
        let mcp = AgentFeedItem(id: "m", kind: .tool, text: "call_mcp_tool", title: "ymux_read_goal", output: "中文")
        h.c.liveOutput.setFeed([read, mcp], for: id)
        let revision = h.c.liveOutput.feedState(for: id).revision
        for tab in ["context", "calls"] {
            let result = try await h.remote.inspectSession(.init(sessionID: id, threadID: feed.threadID, tab: tab))
            let batch = try XCTUnwrap(result.sections.first { $0.shape == "ledger" }?.calls?.last)
            XCTAssertEqual(batch.turnNumber, 2)
            XCTAssertEqual(batch.callInTurn, 2)
            XCTAssertEqual(batch.delta, 780)
            let entries = try XCTUnwrap(batch.toolEntries)
            XCTAssertEqual(entries.map(\.canJump), [true, true, false])
            XCTAssertEqual(entries.map(\.outputBytes), [18200, 6, nil])
            XCTAssertEqual(entries.first?.argumentBytes, 52)
            XCTAssertEqual(entries.first?.subtitle, "/a/SKILL.md")
            XCTAssertEqual(entries.last?.id, "gone")
        }
        XCTAssertEqual(h.c.liveOutput.feedState(for: id).revision, revision)
        XCTAssertNil(log.calls.last?.toolEntries)
        XCTAssertNil(log.calls.last?.turnNumber)
    }

    func testRemoteInspectionAndOlderHostFallback() async throws {
        let h = try await hosted(), id = h.f.worker
        let feed = openPanel(h)
        await h.remote.loadSessionFeed(id)
        try await wait("feed ready") { h.remote.liveOutput.feed(for: id).count == 1 }
        let revision = h.remote.liveOutput.feedState(for: id).revision
        h.c.ledger(id).record(.init(id: "1", turnID: "t", prompt: 75000, output: 42))
        try await wait("meter") { h.remote.liveOutput.meterChannel(for: id).value?.used == 75000 }
        XCTAssertEqual(h.remote.liveOutput.feedState(for: id).revision, revision)
        let request = SessionInspectRequest(sessionID: id, threadID: feed.threadID, tab: "instructions")
        h.c.ledger(id).document("Turn context", "private-injection", source: "test")
        let response = try await h.remote.inspectSession(request)
        XCTAssertTrue(response.sections.contains { $0.document == "private-injection" })
        let encoded = try JSONEncoder().encode(h.c.liveOutput.feed(for: id))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private-injection"))
        let old = try await hosted(withholding: ["session.inspect"])
        do {
            _ = try await old.remote.inspectSession(request)
            XCTFail("An older host should not receive an inspection request")
        } catch { XCTAssertTrue(error.localizedDescription.contains("Update ymux")) }
    }

    func testReloadRereadsOnOwningHostAndOlderHostsHideIt() async throws {
        let h = try await hosted(), id = h.f.worker
        let feed = openPanel(h)
        h.c.publishFeed(feed)
        let host: any WorkspaceHost = h.remote
        XCTAssertTrue(host.supportsFeedReload)
        await host.loadSessionFeed(id)
        XCTAssertEqual(host.liveOutput.feed(for: id).map(\.text), ["Build the fence"])
        let folder = h.c.claudeProjectsDirectory.appendingPathComponent(GoalMovePackage.claudeFolderName(h.f.project))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent(feed.threadID + ".jsonl")
        try #"{"type":"user","uuid":"flushed","message":{"content":"now on disk"}}"#.write(to: path, atomically: true, encoding: .utf8)
        await host.loadSessionFeed(id)
        XCTAssertEqual(host.liveOutput.feed(for: id).map(\.id), ["u"])
        await host.reloadSessionFeed(id)
        XCTAssertEqual(host.liveOutput.feed(for: id).map(\.id), ["flushed"])
        XCTAssertEqual(h.c.liveOutput.feed(for: id).map(\.id), ["flushed"])
        let old = try await hosted(withholding: [HostAPI.Feature.sessionFeedReload.rawValue])
        XCTAssertFalse(old.remote.supportsFeedReload)
    }

    func testAMacFollowsARemoteAgentInThePanel() async throws {
        let h = try await hosted(), id = h.f.worker; _ = openPanel(h)
        // Usually read before the host published its first item, which then comes as a change.
        await h.remote.loadSessionFeed(id)
        try await wait("the first item") { h.remote.liveOutput.feed(for: id).map(\.text) == ["Build the fence"] }
        try await wait("the mode") { h.remote.view.session(id)?.usesNativeFeed == true }
        for word in 1...40 { h.c.feed(id) { $0.stream("word\(word) ", id: "a", kind: .assistant) }; try await Task.sleep(nanoseconds: 5_000_000) }
        try await wait("streamed text") { h.remote.liveOutput.feed(for: id).last?.text.hasSuffix("word40 ") == true }
        XCTAssertTrue(same(h, id))
        // Asking again while text streams doesn't lose or repeat any.
        for word in 41...80 {
            h.c.feed(id) { $0.stream("word\(word) ", id: "a", kind: .assistant) }
            if word % 4 == 0 { Task { await h.remote.loadSessionFeed(id) } }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await wait("all of it") { h.c.liveOutput.feed(for: id).last?.text.hasSuffix("word80 ") == true && self.same(h, id) }
        XCTAssertEqual(h.remote.liveOutput.feed(for: id).last?.text, (1...80).map { "word\($0) " }.joined())
    }
    func testAnOlderHostKeepsItsTerminals() async throws {
        let h = try await hosted(withholding: [HostAPI.Feature.sessionPanel.rawValue]), id = h.f.worker
        XCTAssertEqual(h.remote.headlessBlocker(id), "Update ymux on remote-box to use Chat UI for this agent.")
        do { try await h.remote.setHeadless(id, true); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "Chat UI isn't available for a remote host in this version") }
        // Its feeds still come whole.
        _ = openPanel(h); await h.remote.loadSessionFeed(id)
        h.c.feed(id) { $0.stream("Hello", id: "a", kind: .assistant) }
        try await wait("whole feed") { h.remote.liveOutput.feed(for: id).count == 2 }
    }
    func testSwitchingARemoteAgent() async throws {
        let h = try await hosted(), id = h.f.worker, at = h.f.index(id)
        h.c.state.sessions[at].modelChoice = ModelChoice(provider: .codex, model: "gpt", effort: "low")
        try await wait("provider") { h.remote.view.session(id)?.provider == .codex }
        XCTAssertNil(h.remote.headlessBlocker(id))
        try await h.remote.setHeadless(id, true)
        XCTAssertEqual(h.c.state.sessions[at].headless, true)
        try await wait("shown") { h.remote.view.session(id)?.usesNativeFeed == true }
        // Its terminal isn't attached any more.
        XCTAssertFalse(h.c.state.sessions[at].canAttachTerminal)
        try await h.remote.setHeadless(id, false)
        try await wait("back") { h.remote.view.session(id)?.usesNativeFeed == false }
        h.c.state.sessions[at].modelChoice = ModelChoice(provider: .claude, model: "opus", effort: "low"); h.c.state.sessions[at].activeTurn = "t"
        do { try await h.remote.setHeadless(id, true); XCTFail("It works") } catch { XCTAssertTrue(error.localizedDescription.contains("wait for it to finish"), error.localizedDescription) }
    }

    func testTheDefaultForNewAgents() throws {
        var settings = Settings(); XCTAssertFalse(AgentProvider.allCases.contains { settings.opensInPanel($0) })
        settings.setOpensInPanel(.claude, true); settings.setOpensInPanel(.pi, true); settings.setOpensInPanel(.agy, true)
        XCTAssertEqual(settings.panelProviders, [.claude, .pi]); XCTAssertTrue(settings.opensInPanel(.claude)); XCTAssertFalse(settings.opensInPanel(.codex))
        // A remote host does as the Mac says, whatever it had itself.
        let wire = HostWorkspaceMapping.modelSettings(settings.modelsForRemoteHosts)
        let sent = try JSONDecoder().decode(HostAPI.ModelSettings.self, from: JSONEncoder().encode(wire))
        var host = Settings(); host.panelProviders = [.codex]; host.clientModels = HostWorkspaceMapping.modelSettings(sent)
        XCTAssertTrue(host.opensInPanel(.pi)); XCTAssertFalse(host.opensInPanel(.codex))
        settings.setOpensInPanel(.claude, false); settings.setOpensInPanel(.pi, false); XCTAssertNil(settings.panelProviders)
        host.clientModels = settings.modelsForRemoteHosts; XCTAssertFalse(host.opensInPanel(.codex))
    }

    /// A goal's new lead shows as the one before it did, whatever new agents do by default.
    func testANewLeadShowsAsTheOneBefore() async throws {
        for panel in [false, true] {
            let f = try HibernationFixture(), c = f.c
            defer { c.claudeTransport?.stop(); f.tearDown() }
            c.state.settings.setOpensInPanel(.claude, !panel)
            c.state.sessions[f.index(f.lead)].headless = panel ? true : nil
            try c.startNewLead(insteadOf: f.lead)
            await f.ticking("a new lead") { c.goalOwner(c.state.goals![0]).map { $0.id != f.lead } == true }
            let lead = try XCTUnwrap(c.goalOwner(c.state.goals![0]))
            XCTAssertEqual(lead.headless == true, panel); XCTAssertEqual(lead.usesNativeFeed, panel)
        }
    }

    func testThePhoneFollowsTheConversation() async throws {
        let h = try await hosted(), id = h.f.worker, goal = h.f.goal; h.service.timelineWait = 1
        let pipe = MemoryPipe(); h.service.serve(pipe.host, caller: .human(via: "phone"))
        let phone = HostClient(timeout: 10); try await phone.connect(pipe.client)
        defer { pipe.client.close() }
        do { _ = try await phone.sessionTimeline(goalID: goal, sessionID: id); XCTFail("It has a terminal") } catch { XCTAssertTrue("\(error)".contains("terminal"), "\(error)") }
        _ = openPanel(h)
        for n in 0..<100 { h.c.feed(id) { $0.upsert(AgentFeedItem(id: "t\(n)", kind: .tool, text: "run_command", title: "ls", output: String(repeating: "x", count: 5000))) } }
        try await wait("feed") { h.c.liveOutput.feed(for: id).count == 101 }
        var known = try await phone.sessionTimeline(goalID: goal, sessionID: id)
        XCTAssertEqual(known.items.count, HostService.timelineWindow); XCTAssertEqual(known.earlier, 21); XCTAssertNil(known.base)
        XCTAssertEqual(known.items.last?.output?.count, 1501); XCTAssertEqual(known.items.last?.outputTruncated, true)
        // Nothing new: it waits, then says so. Other requests don't wait for it.
        let start = Date(); async let quiet = phone.sessionTimeline(goalID: goal, sessionID: id, known: known)
        try await phone.loadChoices(); XCTAssertLessThan(Date().timeIntervalSince(start), 0.8)
        let same = try await quiet; XCTAssertEqual(same.items, []); XCTAssertEqual(same.base, known.revision); XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.9)
        // Something new comes at once, and only that.
        h.service.timelineWait = 20
        async let news = phone.sessionTimeline(goalID: goal, sessionID: id, known: known)
        try await Task.sleep(nanoseconds: 200_000_000); h.c.feed(id) { $0.stream("Done.", id: "a", kind: .assistant) }
        let change = try await news; XCTAssertEqual(change.items.map(\.text), ["Done."]); XCTAssertEqual(change.activeStatus, "Responding…")
        known.items = try XCTUnwrap(change.items(changing: known.items)); XCTAssertEqual(known.items.count, HostService.timelineWindow); XCTAssertEqual(known.items.last?.text, "Done.")
        let agents = try XCTUnwrap(h.service.goalsList().goals.first { $0.id == goal }?.agents)
        XCTAssertEqual(agents.first { $0.id == id }?.panel, true)
    }
}
