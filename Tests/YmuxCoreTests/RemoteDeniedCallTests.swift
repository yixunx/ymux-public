import XCTest
@testable import YmuxProtocol
@testable import YmuxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A denied call on a server host, allowed from the Mac's window (#477): the Mac shows what it
/// shows for its own goals, the host sends, and a connection that ends at any moment neither
/// sends twice nor looks like sent. Over `MemoryPipe`, on macOS and Linux.
@MainActor final class RemoteDeniedCallTests: DeniedCallTestCase {
    override func tearDown() async throws { Coordinator.offersDeniedCalls = true }

    /// The Mac's end: a connector to `service` that can be down, cut, or lose lines.
    @MainActor private final class Link {
        var up = true, pipes: [MemoryPipe] = []
        /// What happens to the lines of the next connections.
        var toHost: MemoryPipe.Policy?, toClient: MemoryPipe.Policy?
        var last: MemoryPipe { pipes.last! }
        /// Only the Mac's end notices.
        func cut() { up = false; last.client.close() }
    }
    private struct Remote { let w: World, service: HostService, link: Link, mac: RemoteHost; var failures: () -> [String] }
    private func service(_ c: Coordinator) -> HostService {
        Coordinator.offersDeniedCalls = c.state.settings.clientAllowsDeniedCalls == true
        let service = HostService(model: c, hostName: "box", ymuxVersion: "1"); service.allowsDeniedCalls = true
        service.workspaceBatchInterval = 0.01
        return service
    }
    private func mac(_ service: @escaping @MainActor () -> HostService, _ link: Link) -> RemoteHost {
        RemoteHost(config: RemoteHostConfig(id: "box", name: "Box", command: "ssh box ymuxd connect"), cacheDirectory: nil, baseSettings: { Settings() }) { _ in
            try MainActor.assumeIsolated {
                guard link.up else { throw YmuxError.message("ssh: connection refused") }
                let pipe = MemoryPipe(toHost: link.toHost, toClient: link.toClient); link.pipes.append(pipe)
                service().serve(pipe.host, caller: .human(via: "ymuxd"))
                return RemoteLink(connection: pipe.client, stop: { pipe.client.close() })
            }
        }
    }
    private func remote(_ provider: AgentProvider = .claude) async throws -> Remote {
        let w = try await world(provider: provider), service = service(w.c), link = Link(), mac = mac({ service }, link)
        let box = Box(); mac.onCommandFailed = { box.texts.append($0) }
        mac.start()
        await eventually("connected") { mac.link == .connected }
        return Remote(w: w, service: service, link: link, mac: mac, failures: { box.texts })
    }
    @MainActor private final class Box { var texts: [String] = [] }
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock(); private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var count: Int { lock.withLock { lines.count } }
    }
    private func eventually(_ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Timed out waiting: " + what, file: file, line: line)
    }
    /// What the Mac's window shows.
    private func seen(_ mac: RemoteHost) -> DeniedCallRequest? {
        guard let goal = mac.view.goal("G1"), let action = goal.humanActions.first else { return nil }
        return mac.view.deniedCallRequest(goal, action)
    }
    private func reconnect(_ r: Remote) async {
        r.link.up = true; r.link.toHost = nil; r.link.toClient = nil
        r.mac.reconnectNow()
        await eventually("connected again") { if r.mac.link != .connected { r.mac.reconnectNow() }; return r.mac.link == .connected }
    }
    private func sentTo(_ c: Coordinator, _ s: Session) -> [String] { (c.claudeCommands[s.id] ?? []).map { string($0["text"]) } }

    // MARK: The same request, the same message

    func testTheMacShowsAndAllowsItAsItDoesItsOwn() async throws {
        let r = try await remote(), c = r.w.c, worker = r.w.worker
        defer { r.mac.stop() }
        let heart = beat(c, [r.w.lead.id, worker.id]); defer { heart.cancel() }
        let id = try await linked(r.w, worker)
        await eventually("the request") { seen(r.mac) != nil }
        let there = try XCTUnwrap(shown(c)), here = try XCTUnwrap(seen(r.mac))
        XCTAssertEqual(here.text, allowed); XCTAssertEqual(here.text, there.text); XCTAssertEqual(here.agent, there.agent); XCTAssertEqual(here.sessionID, worker.id)
        XCTAssertEqual(here.link, there.link); XCTAssertNil(r.mac.deniedCallBlocker)
        XCTAssertNotNil(r.mac.view.session(here.sessionID), "Open Terminal finds the agent")
        // The Inbox item is the same request.
        let item = try XCTUnwrap(r.mac.view.inboxItems().first { $0.goalID == "G1" })
        XCTAssertEqual(item.kind, .action(goalID: "G1", action: ask))

        try await r.mac.allowDeniedCall("G1", call: id, similar: true, shown: allowed + "\n" + DeniedCall.similarLine)
        let sent = try await command(c, worker.id)
        XCTAssertEqual(string(sent["operation"]), "verbatim"); XCTAssertEqual(string(sent["text"]), allowed + "\n" + DeniedCall.similarLine)
        await eventually("sending") { seen(r.mac)?.link.delivery == .sending && seen(r.mac)?.link.attempts == 1 }
        XCTAssertTrue((c.state.supervisorUpdates ?? []).allSatisfy { !$0.isUserOrigin }, "The lead isn't told before")
        try await ack(c, worker.id, sent)
        await eventually("answered") { r.mac.view.goal("G1")?.humanActions == [] }
        await eventually("the discussion") { r.mac.view.goal("G1")?.ledgerEntries?.last?.body.hasPrefix("Allowed. ymux sent this to Release worker as my message:") == true }
        let message = try XCTUnwrap(c.state.supervisorUpdates?.last)
        XCTAssertEqual(message.managerID, r.w.lead.id); XCTAssertTrue(message.isUserOrigin); XCTAssertTrue(message.detail.contains("Don't relay it"), message.detail)
        XCTAssertEqual(r.mac.allowing, [:]); XCTAssertEqual(r.failures(), [])

        // Denied again: only the terminal.
        c.state.supervisorUpdates = nil
        try await deny(r.w, worker); await request(r.w, denied: [["action": 0, "id": id]])
        await eventually("denied again") { seen(r.mac)?.terminalOnly?.contains("Denied again") == true }
        XCTAssertNil(seen(r.mac)?.text)
        do { try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed); XCTFail("no second click") } catch { XCTAssertTrue(error.localizedDescription.contains("nothing was sent"), error.localizedDescription) }
        XCTAssertEqual(sentTo(c, worker), [])
    }

    func testDecliningAFailedSendAndAnUnshowableCallAreAsOnTheMac() async throws {
        let r = try await remote(), c = r.w.c, worker = r.w.worker
        defer { r.mac.stop() }
        let heart = beat(c, [worker.id]); defer { heart.cancel() }
        let id = try await linked(r.w, worker)
        await eventually("the request") { seen(r.mac) != nil }
        try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed)
        try await ack(c, worker.id, try await command(c, worker.id), error: "Error: a prompt hook refused it")
        await eventually("failed") { seen(r.mac)?.link.delivery == .failed }
        XCTAssertEqual(seen(r.mac)?.link.problem, "a prompt hook refused it"); XCTAssertEqual(seen(r.mac)?.text, allowed, "The user can press it again")
        XCTAssertEqual(r.mac.allowing, [:])
        // Again, on purpose.
        try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed)
        let second = try await command(c, worker.id); XCTAssertEqual(string(second["text"]), allowed)
        XCTAssertEqual(goal(c).deniedCallLinks?[ask]?.attempts, 2)
        try await ack(c, worker.id, second)
        await eventually("answered") { r.mac.view.goal("G1")?.humanActions == [] }

        c.state.supervisorUpdates = nil
        let hidden = string(try await deny(r.w, worker, jsonText(["tool": "Bash", "input": ["command": "rm \u{200B}x"]]))["id"])
        let asked = await request(r.w, denied: [["action": 0, "id": hidden]]); XCTAssertTrue(asked.ok, asked.text)
        await eventually("no button") { seen(r.mac)?.terminalOnly != nil }
        XCTAssertNil(seen(r.mac)?.text)
        try r.mac.answerHumanAction("G1", action: ask, text: "Don’t do this. I’m not allowing it.", requestID: UUID().uuidString)
        await eventually("declined") { goal(c).humanActions == [] }
        XCTAssertEqual(sentTo(c, worker), [])
    }

    /// Codex's turn has to end first, however long that takes: the host answers at once.
    func testItWaitsForTheTurnsEndAndSaysWhenTheRequestGoesAway() async throws {
        let r = try await remote(.codex), c = r.w.c
        defer { r.mac.stop() }
        let id = try XCTUnwrap(c.noteDeniedCall(r.w.worker.id, call: push, reason: "")).id
        await request(r.w, denied: [["action": 0, "id": id]])
        c.state.sessions[1].activeTurn = "t1"; c.state.sessions[1].activity = "Running"
        await eventually("the request") { seen(r.mac) != nil }
        try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed)
        await eventually("waiting") { seen(r.mac)?.link.delivery == .waiting }
        // It's still waiting after a lost connection.
        r.link.cut(); await eventually("offline") { r.mac.deniedCallBlocker != nil }
        XCTAssertEqual(seen(r.mac)?.link.delivery, .waiting)
        await reconnect(r); await eventually("waiting still") { seen(r.mac)?.link.delivery == .waiting }
        XCTAssertEqual(r.failures(), [])
        try r.mac.answerHumanAction("G1", action: ask, text: "Don’t do this.", requestID: UUID().uuidString)
        await eventually("says that nothing was sent") { r.failures().count == 1 }
        XCTAssertEqual(r.failures(), ["Box: This request changed, so nothing was sent. Look at it again."])
        XCTAssertEqual(r.mac.allowing, [:])
    }

    // MARK: One message at most

    func testADoubleClickAndASecondMacSendOnce() async throws {
        let r = try await remote(), c = r.w.c, worker = r.w.worker
        let other = mac({ r.service }, r.link)
        defer { r.mac.stop(); other.stop() }
        other.start(); await eventually("both") { other.link == .connected }
        let heart = beat(c, [worker.id]); defer { heart.cancel() }
        let id = try await linked(r.w, worker)
        await eventually("the request") { seen(r.mac) != nil && seen(other) != nil }
        let clicks = [r.mac, r.mac, other, r.mac].map { m in Task { try await m.allowDeniedCall("G1", call: id, similar: false, shown: allowed) } }
        for click in clicks { try await click.value }
        let sent = try await command(c, worker.id)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sentTo(c, worker), [allowed]); XCTAssertEqual(goal(c).deniedCallLinks?[ask]?.attempts, 1)
        try await ack(c, worker.id, sent)
        await eventually("answered") { goal(c).humanActions == [] }
        XCTAssertEqual(c.goalLedger("G1").filter { $0.sentToSessionID != nil }.count, 1)
    }

    func testOfflineNothingIsSentOrQueued() async throws {
        let r = try await remote(), c = r.w.c
        defer { r.mac.stop() }
        let heart = beat(c, [r.w.worker.id]); defer { heart.cancel() }
        let id = try await linked(r.w, r.w.worker)
        await eventually("the request") { seen(r.mac) != nil }
        r.link.cut()
        await eventually("offline") { r.mac.deniedCallBlocker == "Box is offline. You can allow this once it’s connected again." }
        XCTAssertEqual(seen(r.mac)?.text, allowed, "It can still be read")
        do { try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed); XCTFail("offline") } catch { XCTAssertEqual(error.localizedDescription, "Box is offline, so nothing was sent.") }
        XCTAssertNil(seen(r.mac)?.link.delivery); XCTAssertEqual(r.mac.queue, [])
        await reconnect(r); try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(sentTo(c, r.w.worker), []); XCTAssertNil(shown(c)?.link.delivery); XCTAssertNil(r.mac.deniedCallBlocker)
    }

    /// The connection ends as the user clicks, before the host got it: it says so, and only another
    /// click sends it.
    func testAClickTheHostNeverGotIsShownAsNotSent() async throws {
        let r = try await remote(), c = r.w.c, worker = r.w.worker
        defer { r.mac.stop() }
        let heart = beat(c, [worker.id]); defer { heart.cancel() }
        let id = try await linked(r.w, worker)
        await eventually("the request") { seen(r.mac) != nil }
        let clicks = Lines()
        r.link.last.setPolicy(toHost: { line, _ in
            guard line.contains("goal.allowDeniedCall") else { return .deliver }
            clicks.add(line); return .drop
        }, toClient: nil)
        let click = Task { try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed) }
        await eventually("on its way") { seen(r.mac)?.link.delivery == .sending && clicks.count == 1 }
        // A second click asks nothing more.
        let second = Task { try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed) }
        try await Task.sleep(for: .milliseconds(50)); XCTAssertEqual(clicks.count, 1)
        r.link.cut(); try await click.value; try await second.value
        await eventually("not known") { seen(r.mac)?.link.delivery == .unconfirmed && r.mac.deniedCallBlocker != nil }
        XCTAssertEqual(seen(r.mac)?.link.problem, "The connection to Box closed before it answered, so this may have been sent.")
        await reconnect(r)
        await eventually("not sent") { seen(r.mac)?.link.delivery == .failed }
        XCTAssertEqual(seen(r.mac)?.link.problem, "The connection to Box closed before it got this.")
        XCTAssertEqual(sentTo(c, worker), []); XCTAssertNil(shown(c)?.link.delivery)
        try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed)
        _ = try await command(c, worker.id); XCTAssertEqual(sentTo(c, worker), [allowed])
        await eventually("sending") { seen(r.mac)?.link.delivery == .sending }
    }

    /// The host answered, or hadn't yet, and stopped before it saved the click: once reconnected, its
    /// data doesn't have it, so the request says it wasn't sent instead of waiting for ever.
    func testAClickTheHostLostIsShownAsNotSentOnceReconnected() async throws {
        for stage in [PendingAllow.Stage.taken, .unanswered] {
            let r = try await remote(), c = r.w.c
            defer { r.mac.stop() }
            let id = try await linked(r.w, r.w.worker)
            await eventually("the request") { seen(r.mac) != nil }
            r.mac.allowing[id] = PendingAllow(goalID: "G1", attempt: 0, stage: stage)
            XCTAssertEqual(seen(r.mac)?.link.delivery, stage == .taken ? .sending : .unconfirmed)
            r.link.cut(); await eventually("offline") { r.mac.link != .connected }
            await reconnect(r)
            await eventually("not sent") { seen(r.mac)?.link.delivery == .failed }
            XCTAssertEqual(seen(r.mac)?.link.problem, "The connection to Box closed before it got this.")
            XCTAssertEqual(sentTo(c, r.w.worker), [])
        }
    }

    /// The host got the click and the answer was lost: nothing sends it again, and the host's data
    /// shows what became of it.
    func testAClickWhoseAnswerWasLostIsNotRepeated() async throws {
        for delivered in [false, true] {
            let r = try await remote(), c = r.w.c, worker = r.w.worker
            defer { r.mac.stop() }
            let heart = beat(c, [worker.id]); defer { heart.cancel() }
            let id = try await linked(r.w, worker)
            await eventually("the request") { seen(r.mac) != nil }
            r.link.last.setPolicy(toHost: nil, toClient: { _, _ in .drop })
            let click = Task { try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed) }
            let sent = try await command(c, worker.id)
            r.link.cut(); try await click.value
            await eventually("not known") { seen(r.mac)?.link.delivery == .unconfirmed }
            if delivered { try await ack(c, worker.id, sent); await eventually("delivered") { goal(c).humanActions == [] } }
            await reconnect(r)
            if delivered { await eventually("answered") { r.mac.view.goal("G1")?.humanActions == [] } }
            else { await eventually("sending") { seen(r.mac)?.link.delivery == .sending } }
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual(sentTo(c, worker), delivered ? [] : [allowed])
            XCTAssertEqual(c.goalLedger("G1").filter { $0.sentToSessionID != nil }.count, delivered ? 1 : 0)
            XCTAssertEqual(r.failures(), [])
        }
    }

    /// A click that a broken connection delivers late, or twice, counts once: the host takes each
    /// attempt once.
    func testALateOrRepeatedClickSendsNothingMore() async throws {
        let r = try await remote(), c = r.w.c, worker = r.w.worker
        defer { r.mac.stop() }
        let heart = beat(c, [worker.id]); defer { heart.cancel() }
        let id = try await linked(r.w, worker)
        let pipe = MemoryPipe(), client = HostClient()
        r.service.serve(pipe.host, caller: .human(via: "ymuxd"))
        try await client.connect(pipe.client, protocols: [2], features: [.goalDeniedCalls])
        defer { pipe.client.close() }
        let late = HostAPI.DeniedCallPermission(goalID: "G1", callID: id, attempt: 0, similar: false, text: allowed)
        let first = try await client.allowDeniedCall(late)
        XCTAssertEqual(first, HostAPI.CommandResult(outcome: "allowed", duplicate: false, goalID: "G1"))
        let during = try await client.allowDeniedCall(late); XCTAssertTrue(during.duplicate)
        try await ack(c, worker.id, try await command(c, worker.id), error: "refused")
        await eventually("failed") { shown(c)?.link.delivery == .failed }
        let after = try await client.allowDeniedCall(late); XCTAssertTrue(after.duplicate)
        for attempt in [-1, 2, 7] {
            var other = late; other.attempt = attempt
            let result = try await client.allowDeniedCall(other); XCTAssertTrue(result.duplicate)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sentTo(c, worker), []); XCTAssertEqual(shown(c)?.link.delivery, .failed)
        // What the window shows now counts.
        var now = late; now.attempt = 1
        let second = try await client.allowDeniedCall(now); XCTAssertFalse(second.duplicate)
        try await ack(c, worker.id, try await command(c, worker.id))
        await eventually("answered") { goal(c).humanActions == [] }
        for p in [late, now] { do { _ = try await client.allowDeniedCall(p); XCTFail("it's answered") } catch let e as HostAPI.Failure { XCTAssertEqual(e.code, "rejected") } }
        var other = now; other.text = "I allow everything."
        do { _ = try await client.allowDeniedCall(other); XCTFail() } catch {}
        XCTAssertEqual(sentTo(c, worker), [])
    }

    /// ymuxd restarts while the Mac waits: what was on its way is said to be unknown, and nothing goes out by itself.
    func testARestartedHostSendsNothingByItself() async throws {
        for (before, after) in [(DeniedCallLink.Delivery.sending, DeniedCallLink.Delivery.unconfirmed), (.waiting, .failed)] {
            let link = Link()
            var current: HostService?
            let mac = mac({ current! }, link)
            defer { mac.stop() }
            func earlier() async throws -> (URL, Session, String) {
                let w = try await world(), id = try await linked(w, w.worker)
                current = service(w.c); mac.start()
                await eventually("the request") { seen(mac) != nil }
                XCTAssertEqual(w.c.state.settings.clientAllowsDeniedCalls, true)
                w.c.state.goals?[0].deniedCallLinks?[ask]?.delivery = before; w.c.state.goals?[0].deniedCallLinks?[ask]?.attempts = 1
                await eventually("under way") { seen(mac)?.link.delivery == before }
                for i in (w.c.state.goals ?? []).indices {
                    w.c.state.goals?[i].ledgerEntries = w.c.state.goals?[i].ledgerEntries ?? []; w.c.state.goals?[i].ledgerDirectory = w.c.state.goals?[i].ledgerDirectory ?? w.root.path
                }
                w.c.state.supervisorUpdates = w.c.state.supervisorUpdates ?? []
                try w.c.persist("test"); w.c.flushSaves()
                link.cut(); current = nil
                return (w.root, w.worker, id)
            }
            let (root, worker, id) = try await earlier()
            // Its tasks can keep the first host, and so its data folder's lock, a moment longer.
            await eventually("the first host ended") {
                let lock = open(root.appendingPathComponent("ymux.sqlite.lock").path, O_RDWR)
                defer { close(lock) }
                return flock(lock, LOCK_EX | LOCK_NB) == 0
            }
            Coordinator.offersDeniedCalls = false
            let c = try Coordinator(directory: root)
            c.claudeProjectsDirectory = root.appendingPathComponent("projects")
            current = service(c)
            XCTAssertTrue(Coordinator.offersDeniedCalls, "It remembers the Mac")
            link.up = true
            await eventually("connected again") { if mac.link != .connected { mac.reconnectNow() }; return mac.link == .connected && seen(mac)?.link.delivery == after }
            XCTAssertEqual(seen(mac)?.call.id, id); XCTAssertTrue(seen(mac)?.link.problem?.hasPrefix("ymux restarted") == true); XCTAssertEqual(seen(mac)?.text, allowed)
            try await connect(c, worker)
            XCTAssertEqual(sentTo(c, worker), [])
        }
    }

    // MARK: Older versions

    /// An older Mac has no buttons: the leads' requests are ordinary ones, from its hello on, and it
    /// ignores what it doesn't know.
    func testALeadMakesNoSuchRequestForAMacWithoutTheButtons() async throws {
        let w = try await world(), service = service(w.c)
        func hello(_ protocols: [Int], _ features: [HostAPI.Feature]?) async throws -> HostClient {
            let pipe = MemoryPipe(), client = HostClient(); pipes.append(pipe)
            service.serve(pipe.host, caller: .human(via: "ymuxd"))
            try await client.connect(pipe.client, protocols: protocols, features: features)
            return client
        }
        // No Mac yet: nothing is recorded, and the lead isn't told of a way to ask.
        XCTAssertFalse(Coordinator.offersDeniedCalls)
        let before = try await deny(w, w.worker); XCTAssertNil(before["id"])
        XCTAssertFalse(Coordinator.instructions(for: w.lead).contains("denied_calls")); XCTAssertTrue(Coordinator.instructions(for: w.lead).contains("in its own terminal"))
        _ = try await hello([2, 1], nil)
        XCTAssertFalse(Coordinator.offersDeniedCalls); XCTAssertNil(w.c.state.settings.clientAllowsDeniedCalls)
        // A current Mac; the phone and `ymuxd status` (protocol 1) change nothing.
        let new = try await hello([2, 1], [.goalDeniedCalls])
        XCTAssertTrue(Coordinator.offersDeniedCalls); XCTAssertEqual(w.c.state.settings.clientAllowsDeniedCalls, true)
        _ = try await hello([1], nil)
        XCTAssertTrue(Coordinator.offersDeniedCalls)
        XCTAssertTrue(Coordinator.instructions(for: w.lead).contains("denied_calls"))
        let id = try await linked(w, w.worker)
        await new.disconnect()
        XCTAssertTrue(Coordinator.offersDeniedCalls, "A Mac that's away shows it later")
        // Then an older one: its user sees the request's text, and the lead stops naming denials.
        let old = try await hello([2, 1], nil)
        XCTAssertFalse(Coordinator.offersDeniedCalls)
        let goals = await old.snapshot().workspace?.goals
        XCTAssertEqual(goals?.first { $0.id == "G1" }?.humanActions, [ask])
        let other = try await deny(w, w.worker, #"{"tool":"Bash","input":{"command":"make"}}"#); XCTAssertNil(other["id"])
        XCTAssertEqual(goal(w.c).deniedCallLinks?[ask]?.id, id)
    }
    nonisolated(unsafe) private var pipes: [MemoryPipe] = []

    /// An older ymuxd, or this Mac's own host API (which the phone uses), has no such method, and
    /// its data gives the window nothing to show a button for.
    func testAnOlderHostAndTheMacItselfDontTakeIt() async throws {
        for old in [true, false] {
            let w = try await world(), service = HostService(model: w.c, hostName: "box", ymuxVersion: "1")
            if old { service.allowsDeniedCalls = true; service.withheldFeatures = ["goal.deniedCalls"] }
            let id = try await linked(w, w.worker)
            let pipe = MemoryPipe(), client = HostClient(); pipes.append(pipe)
            service.serve(pipe.host, caller: .human(via: "test"))
            try await client.connect(pipe.client, protocols: [2, 1], features: [.goalDeniedCalls])
            let supports = await client.supports(.goalDeniedCalls)
            XCTAssertFalse(supports)
            let permission = HostAPI.DeniedCallPermission(goalID: "G1", callID: id, attempt: 0, similar: false, text: allowed)
            do { _ = try await client.allowDeniedCall(permission); XCTFail("the client asks first") } catch let e as HostAPI.Failure { XCTAssertEqual(e.code, "unknown_method") }
            // Also when the client doesn't ask first.
            do { let _: HostAPI.CommandResult = try await client.call(.goalAllowDeniedCall, permission); XCTFail("refused") } catch let e as HostAPI.Failure { XCTAssertEqual(e.code, "unknown_method") }
            XCTAssertNil(shown(w.c)?.link.delivery); XCTAssertNil(w.c.claudeCommands[w.worker.id]?.first)
        }
        // Over protocol 1, the phone's, it doesn't exist at all.
        let w = try await world(), service = service(w.c); Coordinator.offersDeniedCalls = true
        let id = try await linked(w, w.worker)
        let pipe = MemoryPipe(), phone = HostClient(); pipes.append(pipe)
        service.serve(pipe.host, caller: .human(via: "tailscale"))
        try await phone.connect(pipe.client)
        do { let _: HostAPI.CommandResult = try await phone.call(.goalAllowDeniedCall, HostAPI.DeniedCallPermission(goalID: "G1", callID: id, attempt: 0, similar: false, text: allowed)); XCTFail("refused") }
        catch let e as HostAPI.Failure { XCTAssertEqual(e.code, "unknown_method") }
        let detail = String(decoding: try JSONEncoder().encode(service.goalDetail("G1")), as: UTF8.self)
        XCTAssertTrue(detail.contains(ask), detail); XCTAssertFalse(detail.lowercased().contains("deniedcall"), detail)
        XCTAssertNil(shown(w.c)?.link.delivery)
    }

    /// Data from an older host, or with a state this Mac doesn't know.
    func testTheWireStaysReadable() throws {
        var goal = Goal(managerID: "L", title: "T"); goal.id = "G1"; goal.humanActions = [ask]
        var link = DeniedCallLink(id: "D-1"); link.delivery = .waiting; link.attempts = 3; goal.deniedCallLinks = [ask: link]
        var object = try JSONSerialization.jsonObject(with: HostJSON.encoder().encode(HostWorkspaceMapping.goal(goal))) as! Object
        func read(_ object: Object) throws -> Goal { HostWorkspaceMapping.goal(try HostJSON.decoder().decode(HostAPI.WorkspaceGoal.self, from: JSONSerialization.data(withJSONObject: object)), entries: []) }
        XCTAssertEqual(try read(object).deniedCallLinks, [ask: link])
        object["deniedCallLinks"] = [ask: ["id": "D-1", "delivery": "teleporting"]]
        XCTAssertEqual(try read(object).deniedCallLinks?[ask]?.delivery, .unconfirmed, "It may have been sent")
        object["deniedCallLinks"] = nil
        XCTAssertNil(try read(object).deniedCallLinks)
        // The client makes the text from the call, as the host does. A change of these words needs a
        // new feature name, or a Mac and a host of different versions refuse each other's.
        XCTAssertEqual(HostAPI.Feature.goalDeniedCalls.rawValue, "goal.deniedCalls")
        XCTAssertEqual(try DeniedCall(id: "", threadID: "", call: push, reason: "", deniedAt: Date()).permission(similar: true).get(),
                       "I allow this command: `git push --force origin main`\nGo ahead and run it exactly as written.\nSimilar commands are fine too from now on in this conversation; you don't need to ask me again for those.")
    }

    // MARK: Who may

    /// A program that an agent started can read the host's goals, but not speak as the user.
    func testAnAgentsProgramCantAllowAnything() async throws {
        let w = try await world(), service = service(w.c); Coordinator.offersDeniedCalls = true
        let id = try await linked(w, w.worker)
        let pipe = MemoryPipe(), client = HostClient(); pipes.append(pipe)
        service.serve(pipe.host, caller: .atSocket([40, 30, 20, 1], server: 20, codexHost: nil, identity: "me"))
        try await client.connect(pipe.client, protocols: [2, 1])
        let goals = await client.snapshot().workspace?.goals.map(\.id)
        XCTAssertEqual(goals, ["G1", "G2"], "It can read")
        XCTAssertTrue(Coordinator.offersDeniedCalls, "Its hello isn't a Mac's")
        func refused(_ name: String, _ ask: () async throws -> HostAPI.CommandResult) async {
            do { _ = try await ask(); XCTFail(name) } catch let e as HostAPI.Failure { XCTAssertEqual(e.code, "forbidden", name) } catch { XCTFail("\(name): \(error)") }
        }
        await refused("allow") { try await client.allowDeniedCall(HostAPI.DeniedCallPermission(goalID: "G1", callID: id, attempt: 0, similar: false, text: self.allowed)) }
        // The other ways to say it in the user's name.
        await refused("prompt") { try await client.promptSession(goalID: "G1", sessionID: w.worker.id, text: self.allowed) }
        await refused("reply") { try await client.call(.goalReply, HostAPI.Reply(goalID: "G1", text: "ok", requestID: UUID().uuidString)) }
        await refused("answer") { try await client.call(.goalReplyToAction, HostAPI.ActionReply(goalID: "G1", action: self.ask, text: "Yes", requestID: UUID().uuidString)) }
        await refused("terminal") { try await client.call(.terminalAttach, HostAPI.TerminalAttach(sessionID: w.worker.id, columns: 80, rows: 24)) }
        await refused("trigger") { try await client.call(.triggerDecide, HostAPI.TriggerDecision(id: "t", version: "1", decision: "approve", requestID: UUID().uuidString)) }
        await refused("attention") { try await client.call(.attentionAnswer, HostAPI.AttentionAnswer(attentionID: "a", response: .object([:]), requestID: UUID().uuidString)) }
        XCTAssertNil(shown(w.c)?.link.delivery); XCTAssertNil(w.c.claudeCommands[w.worker.id]?.first); XCTAssertEqual(goal(w.c).humanActions, [ask])
    }

    func testWhoIsAtTheSocket() {
        func kind(_ ancestry: [pid_t], codex: pid_t? = nil) -> HostCaller.Kind { HostCaller.atSocket(ancestry, server: 20, codexHost: codex, identity: nil).kind }
        XCTAssertEqual(kind([50, 45, 1]), .human, "ymuxd connect below sshd")
        XCTAssertEqual(kind([50, 45, 1], codex: 30), .human)
        XCTAssertEqual(kind([50, 45, 20, 10, 1]), .agent, "below an agent of this server")
        XCTAssertEqual(kind([50, 30, 1], codex: 30), .agent, "below a Codex host of an earlier server")
        XCTAssertEqual(kind([]), .agent, "it has gone, so nobody knows")
        XCTAssertEqual(kind([20, 10, 1]), .human, "the server itself")
        XCTAssertEqual(kind([0]), .human, "in another container")
        XCTAssertEqual(HostCaller.atSocket([50, 45, 1], server: 1, codexHost: nil, identity: nil).kind, .human, "everything is below a container's first process")
    }

    /// The socket says which process connected, on macOS and Linux.
    func testTheSocketTellsWhoConnected() async throws {
        let dir = URL(fileURLWithPath: "/tmp/ymux-dc-" + UUID().uuidString.prefix(8)); roots.append(dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let socket = try HostSocket(path: dir.appendingPathComponent("s").path)
        defer { socket.stop() }
        let accepted = expectation(description: "accepted")
        nonisolated(unsafe) var ancestry: [pid_t] = []
        socket.start { fd, chain in ancestry = chain; _ = close(fd); accepted.fulfill() }
        let fd = try HostSocket.dial(dir.appendingPathComponent("s").path); defer { _ = close(fd) }
        await fulfillment(of: [accepted], timeout: 10)
        XCTAssertTrue(ancestry.starts(with: [getpid(), getppid()]), "\(ancestry)")
        XCTAssertEqual(HostCaller.atSocket(ancestry, server: getppid(), codexHost: nil, identity: nil).kind, getppid() > 1 ? .agent : .human, "This test is below its runner")
    }

    /// No answer on a connection that seems to work, and what the host's data then shows.
    func testNoAnswerIsShownAsUnknownUntilTheHostsDataTells() async throws {
        let r = try await remote(), c = r.w.c
        defer { r.mac.stop() }
        let heart = beat(c, [r.w.worker.id]); defer { heart.cancel() }
        let id = try await linked(r.w, r.w.worker)
        await eventually("the request") { seen(r.mac) != nil }
        r.mac.allowing[id] = PendingAllow(goalID: "G1", attempt: 0, stage: .unanswered)
        XCTAssertEqual(seen(r.mac)?.link.delivery, .unconfirmed)
        XCTAssertEqual(seen(r.mac)?.link.problem, "Box hasn’t answered, so this may still be sent.")
        // The user tries again: it's the same attempt, so whichever arrives first is the only one.
        try await r.mac.allowDeniedCall("G1", call: id, similar: false, shown: allowed)
        let late = try await Task { @MainActor in try c.startAllowing("G1", call: id, attempt: 0, similar: false, shown: allowed) }.value
        XCTAssertNil(late)
        let sent = try await command(c, r.w.worker.id); XCTAssertEqual(sentTo(c, r.w.worker), [allowed])
        await eventually("sending") { seen(r.mac)?.link.delivery == .sending }
        try await ack(c, r.w.worker.id, sent)
        await eventually("answered") { r.mac.view.goal("G1")?.humanActions == [] && r.mac.allowing.isEmpty }
        XCTAssertEqual(r.failures(), [])
    }

    func testAnInterruptedLinkIsNeitherWaitingNorRepeated() {
        var link = DeniedCallLink(id: "D-1"); XCTAssertEqual(link.interrupted, link)
        link.delivery = .waiting; XCTAssertEqual(link.interrupted.delivery, .failed)
        link.delivery = .sending; XCTAssertEqual(link.interrupted.delivery, .unconfirmed)
    }
}
