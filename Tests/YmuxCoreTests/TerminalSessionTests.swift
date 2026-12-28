import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import YmuxCore

final class TerminalSessionTests: XCTestCase {
    @MainActor func testClearRetainsGoalOwnerAuthorityAndDiscussionAcrossReload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = dir.appendingPathComponent("projects/work")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var goalID = "", ownerID = "", parentID = ""
        do {
            let c = try Coordinator(directory: dir)
            c.state.settings.projectRoot = project.deletingLastPathComponent().path; c.discoverProjects()
            let fixture = try WebSocketFixture(threadLifecycle: true)
            try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
            defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
            var front = Session(projectID: "meta", title: "Front", workspace: "/tmp", manager: true)
            front.threadID = "front-thread"; parentID = front.id
            var owner = Session(projectID: project.path, title: "Owner", workspace: project.path, manager: true, readOnly: true)
            owner.threadID = "old-owner-thread"; owner.parentID = front.id; owner.coordinatorGeneration = 7; ownerID = owner.id
            var goal = Goal(managerID: owner.id, title: "Keep the owned goal")
            goalID = goal.id; goal.automaticOwner = true; goal.coordinatorGeneration = 7
            goal.workState = "human"; goal.humanActions = ["Review"]; goal.projectIDs = [project.path]
            owner.coordinatorGoalID = goal.id
            var worker = Session(projectID: project.path, title: "Existing report", workspace: project.path)
            worker.parentID = owner.id; worker.goalID = goal.id; worker.threadID = "report-thread"
            var other = Goal(managerID: front.id, title: "Unrelated goal")
            other.automaticOwner = true; other.coordinatorGeneration = 1
            c.state.sessions = [front, owner, worker]; c.state.goals = [goal, other]
            try c.ensureGoalLedger(goal.id)
            try c.ensureGoalLedger(other.id)
            c.state.goals?[0].ledgerEntries?.append(GoalLedgerEntry(author: "You", authorID: "human", kind: "reply", body: "Keep the ledger checkpoint"))
            try c.persist("fixture.owner_before_clear")
            let ledger = c.goalLedger(goal.id)
            let reset = try await c.terminalRequest(owner.id, method: "thread/start", params: ["developerInstructions": NSNull(), "dynamicTools": NSNull()])
            let changed = c.state.sessions[1]
            XCTAssertEqual(changed.id, owner.id); XCTAssertEqual(changed.threadID, "replacement-thread")
            XCTAssertEqual(changed.coordinatorGoalID, goal.id); XCTAssertEqual(changed.coordinatorGeneration, 7)
            XCTAssertEqual(changed.parentID, front.id); XCTAssertEqual(changed.previousThreadIDs, [owner.threadID])
            XCTAssertEqual(c.goalOwner(c.state.goals![0])?.id, owner.id)
            XCTAssertEqual(c.state.goals?[0].managerID, owner.id); XCTAssertEqual(c.state.goals?[0].workState, "human")
            XCTAssertEqual(c.state.goals?[0].humanActions, ["Review"])
            XCTAssertEqual(c.state.sessions[0].threadID, front.threadID); XCTAssertEqual(c.state.sessions[2].parentID, owner.id)
            XCTAssertEqual(c.goalLedger(goal.id), ledger)
            let sent = object(reset["observed"])
            XCTAssertTrue(string(sent["developerInstructions"]).contains(goal.id))
            XCTAssertTrue(string(sent["developerInstructions"]).contains("You are the lead of goal"))
            XCTAssertTrue((sent["dynamicTools"] as? [Object] ?? []).contains { string($0["name"]) == "ymux_read_goal_ledger" })
            // #400: a new Codex thread's ymux_update_goal has action_choices, and its instructions say when to use it.
            let update = (sent["dynamicTools"] as? [Object] ?? []).first { string($0["name"]) == "ymux_update_goal" }
            XCTAssertNotNil(((update?["inputSchema"] as? Object)?["properties"] as? Object)?["action_choices"])
            XCTAssertTrue(string(sent["developerInstructions"]).contains("action_choices"))
            XCTAssertEqual(sent["sandbox"] as? String, "read-only"); XCTAssertEqual(sent["approvalPolicy"] as? String, "on-request")
            XCTAssertTrue(jsonText(try c.goalLedgerPage(goal.id, managerID: owner.id)).contains("Keep the ledger checkpoint"))
            XCTAssertThrowsError(try c.goalLedgerPage(other.id, managerID: owner.id))
        }
        let restored = try Coordinator(directory: dir); restored.discoverProjects()
        let owner = try XCTUnwrap(restored.state.sessions.first { $0.id == ownerID })
        XCTAssertEqual(owner.threadID, "replacement-thread"); XCTAssertEqual(owner.coordinatorGoalID, goalID)
        XCTAssertEqual(owner.coordinatorGeneration, 7); XCTAssertEqual(owner.parentID, parentID)
        XCTAssertEqual(restored.goalOwner(restored.state.goals![0])?.id, ownerID)
        XCTAssertTrue(jsonText(try restored.goalLedgerPage(goalID, managerID: ownerID)).contains("Keep the ledger checkpoint"))
    }

    @MainActor func testClearPersistsNewBindingAndPreservesSessionGraph() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
        let c = try Coordinator(directory: dir)
        var manager = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true, readOnly: true)
        manager.threadID = "old-thread"; manager.intent = "Old intent"; manager.latestOutput = "Old result"; manager.reportedTurnID = "old-turn"
        var peer = Session(projectID: "meta", title: "Peer", workspace: "/tmp", manager: true)
        peer.threadID = "peer-thread"
        var worker = Session(projectID: "work", title: "Worker", workspace: "/tmp"); worker.parentID = manager.id
        c.state.sessions = [manager, peer, worker]
        let goal = try c.updateGoal(managerID: manager.id, args: ["title": "Keep this goal", "human_actions": ["Review"]])
        let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        let response = try await c.terminalRequest(manager.id, method: "thread/start", params: ["cwd": "/", "developerInstructions": NSNull(), "dynamicTools": NSNull()])
        let changed = c.state.sessions[0]
        XCTAssertEqual(changed.id, manager.id); XCTAssertEqual(changed.threadID, "replacement-thread")
        XCTAssertEqual(changed.previousThreadIDs, [manager.threadID]); XCTAssertEqual(changed.revision, 1)
        XCTAssertEqual(changed.intent, ""); XCTAssertEqual(changed.latestOutput, ""); XCTAssertNil(changed.reportedTurnID)
        XCTAssertEqual(c.state.sessions[1].threadID, peer.threadID); XCTAssertEqual(c.state.sessions[2].parentID, manager.id)
        XCTAssertEqual(c.state.goals?.first?.id, goal.id)
        let sent = object(response["observed"])
        XCTAssertEqual(sent["cwd"] as? String, manager.workspace); XCTAssertEqual(sent["sandbox"] as? String, "read-only")
        XCTAssertEqual(sent["approvalPolicy"] as? String, "on-request")
        XCTAssertTrue(string(sent["developerInstructions"]).contains(manager.id))
        XCTAssertTrue((sent["dynamicTools"] as? [Object] ?? []).contains { string($0["name"]) == "ymux_list_goals" })
        c.client.onNotification?("turn/started", ["threadId": "old-thread", "turn": ["id": "late-old-turn"]])
        XCTAssertNil(c.state.sessions[0].activeTurn)
        c.state.sessions[0].reportedTurnID = "inherited-completion"
        _ = try await c.terminalRequest(manager.id, method: "thread/fork", params: ["threadId": "replacement-thread"])
        XCTAssertEqual(c.state.sessions[0].reportedTurnID, "inherited-completion")
        }
        let persisted = try Store(url: dir.appendingPathComponent("ymux.sqlite")).load()
        XCTAssertEqual(persisted.sessions[0].threadID, "forked-thread")
        XCTAssertEqual(persisted.sessions[0].previousThreadIDs, ["old-thread", "replacement-thread"])
    }
    /// #188 RV23-4: a new thread is sent this build's review tools, so it records their
    /// revision even when it keeps a handoff from before revisions were kept; a fork inherits.
    @MainActor func testANewThreadRecordsTheReviewToolRevisionEvenWithAHandoff() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var owner = Session(projectID: "meta", title: "Owner", workspace: "/tmp", manager: true)
        owner.threadID = "old-thread"; owner.handoffContext = "Context from the earlier provider"; owner.threadStartedAt = Date()
        c.state.sessions = [owner]
        XCTAssertNil(c.state.sessions[0].reviewToolRevision); XCTAssertTrue(c.shouldStartBlankTerminal(owner))
        let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        let response = try await c.terminalRequest(owner.id, method: "thread/start", params: [:])
        let changed = c.state.sessions[0]
        XCTAssertEqual(changed.threadID, "replacement-thread"); XCTAssertEqual(changed.handoffContext, owner.handoffContext, "the handoff is kept")
        XCTAssertEqual(changed.reviewToolRevision, Coordinator.reviewToolRevision)
        let reply = (object(response["observed"])["dynamicTools"] as? [Object] ?? []).first { string($0["name"]) == "ymux_reply_review_comment" }
        XCTAssertTrue(((reply?["inputSchema"] as? Object)?["required"] as? [String])?.contains("asks_user") == true, "the tools it was sent require asks_user")
        c.state.sessions[0].reviewToolRevision = nil
        _ = try await c.terminalRequest(owner.id, method: "thread/fork", params: ["threadId": "replacement-thread"])
        XCTAssertNil(c.state.sessions[0].reviewToolRevision, "a fork keeps its source's tools")
    }

    @MainActor func testBlankClearedThreadRecoversDespiteOldConversationReceipts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        var session = Session(projectID: "meta", title: "Cleared", workspace: "/tmp", manager: true)
        session.threadID = "blank-before-restart"; session.previousThreadIDs = ["original"]
        var old = ActionReceipt(sessionID: session.id, operation: "turn/start", detail: "Old work")
        old.time = Date(timeIntervalSinceNow: -60); session.threadStartedAt = Date()
        c.state.sessions = [session]; c.state.receipts = [old]
        try await c.refresh(session.id)
        XCTAssertEqual(c.state.sessions[0].threadID, "replacement-thread")
        XCTAssertEqual(c.state.sessions[0].previousThreadIDs, ["original"])
        XCTAssertEqual(c.state.sessions[0].activity, "Idle")
    }
    @MainActor func testWorkerResetCannotAcquireManagerCatalog() throws {
        let worker = Session(projectID: "work", title: "Worker", workspace: "/tmp")
        let params = try Coordinator.terminalStartParameters(worker, requested: ["cwd": "/", "dynamicTools": Coordinator.tools, "model": "chosen-model"], model: "default-model")
        XCTAssertEqual(params["model"] as? String, "chosen-model")
        XCTAssertEqual(params["cwd"] as? String, worker.workspace)
        XCTAssertTrue(string(params["developerInstructions"]).contains("ymux worker"))
        XCTAssertFalse((params["dynamicTools"] as? [Object] ?? []).contains { string($0["name"]) == "ymux_start_worker" })
    }
    @MainActor func testBusyResetAndForeignResumeDoNotChangeBinding() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let fixture = try WebSocketFixture(threadLifecycle: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        var manager = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        manager.threadID = "current"; manager.activity = "Running"; manager.activeTurn = "working"
        c.state.sessions = [manager]
        for (method, params) in [("thread/start", Object()), ("thread/resume", ["threadId": "someone-else"]), ("thread/fork", ["threadId": "someone-else"])] {
            do { _ = try await c.terminalRequest(manager.id, method: method, params: params); XCTFail("Unexpected operation") } catch {}
        }
        XCTAssertEqual(c.state.sessions[0].threadID, "current"); XCTAssertEqual(c.state.sessions[0].activeTurn, "working")
        XCTAssertTrue(c.state.receipts.isEmpty)
        let result = try await c.terminalRequest(manager.id, method: "thread/unsubscribe", params: ["threadId": "current"])
        XCTAssertEqual(result["status"] as? String, "unsubscribed"); XCTAssertTrue(c.client.connected)
    }
    @MainActor func testResetRetainsExplicitPermissionProfileAndApprovalPolicy() throws {
        let worker = Session(projectID: "work", title: "Worker", workspace: "/tmp")
        let policy: Object = ["activePermissionProfile": ["id": ":read-only"], "approvalPolicy": "untrusted", "approvalsReviewer": "user"]
        let params = try Coordinator.terminalStartParameters(worker, requested: ["permissions": ":full-access", "approvalPolicy": "never"], model: "", effective: policy)
        XCTAssertEqual(params["permissions"] as? String, ":read-only"); XCTAssertNil(params["sandbox"])
        XCTAssertEqual(params["approvalPolicy"] as? String, "untrusted")
        XCTAssertEqual(params["approvalsReviewer"] as? String, "user")
        XCTAssertThrowsError(try Coordinator.terminalStartParameters(worker, requested: [:], model: "", effective: ["sandbox": ["type": "externalSandbox"]]))
    }
    @MainActor func testLostTerminalResponsesKeepOldBindingAndUnknownReceipt() async throws {
        for method in ["thread/start", "turn/start"] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir); let fixture = try WebSocketFixture(dropTurns: true, threadLifecycle: true, dropStarts: true)
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
        var session = Session(projectID: "meta", title: "Manager", workspace: "/tmp", manager: true)
        session.threadID = "original"; session.intent = "Existing assignment"; c.state.sessions = [session]
        do { _ = try await c.terminalRequest(session.id, method: method, params: ["threadId": "original", "input": [["type": "text", "text": "Fixture"]]]); XCTFail("Expected connection loss") } catch {}
        XCTAssertEqual(c.state.sessions[0].threadID, "original"); XCTAssertNil(c.state.sessions[0].previousThreadIDs)
        XCTAssertEqual(c.state.sessions[0].activity, "Unknown")
        XCTAssertEqual(c.state.receipts.count, 1); XCTAssertEqual(c.state.receipts[0].state, "Unknown")
        }
    }
    @MainActor func testRelayAuthenticatesAndTransfersLargeResponsesAndNotifications() async throws {
        let relay = try TerminalRelay(sessionID: "fixture", token: "fixture-token")
        relay.initializeResult = ["userAgent": "fixture"]
        relay.onRequest = { method, params in ["method": method, "echo": params, "large": String(repeating: "x", count: 2 * 1024 * 1024)] }
        try await relay.start(); defer { relay.stop() }
        let port = UInt16(URL(string: relay.endpoint)!.port!)
        // A wrong token is refused at the upgrade: 400 from Network.framework on macOS, 401
        // on Linux. macOS leaves that connection open without a body, so a URLSession client
        // only gives up at its timeout (RPCClient's initialize: 30 s); the raw peer reads the
        // refusal at once (#299).
        let refused = try RawWebSocketPeer(port: port)
        try await refused.write(RawWebSocketPeer.request(token: "wrong"))
        let refusal = try await refused.head()
        XCTAssertTrue(refusal.hasPrefix("HTTP/1.1 4"), "Unauthorized handshake: \(refusal)")
        #if os(Linux)
        let rejected = RPCClient()
        do { try await rejected.connect(endpoint: relay.endpoint, token: "wrong"); XCTFail("Unauthorized handshake") } catch {}
        rejected.disconnect()
        #endif
        // Raw frames, the same bytes against either platform's listener: a masked
        // initialize in two fragments, then a ping, which is answered with its data.
        let pingPeer = try RawWebSocketPeer(port: port)
        let initialize = Array(#"{"id":1,"method":"initialize","params":{}}"#.utf8)
        try await pingPeer.write(RawWebSocketPeer.request(token: "fixture-token")
            + LoopbackWebSocket.frame(opcode: 1, payload: Array(initialize[..<10]), fin: false)
            + LoopbackWebSocket.frame(opcode: 0, payload: Array(initialize[10...])))
        let head = try await pingPeer.head()
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 101"), head)
        let initialized = try await pingPeer.frame()
        XCTAssertEqual(initialized.opcode, 1); XCTAssertFalse(initialized.masked)
        let answer = try JSONSerialization.jsonObject(with: Data(initialized.payload)) as? Object
        XCTAssertEqual(object(answer?["result"])["userAgent"] as? String, "fixture")
        try await pingPeer.write(LoopbackWebSocket.frame(opcode: 9, payload: Array("ping".utf8)))
        let pong = try await pingPeer.frame()
        XCTAssertEqual(pong.opcode, 0xA); XCTAssertEqual(pong.payload, Array("ping".utf8))
        let terminal = RPCClient(); defer { terminal.disconnect() }
        try await terminal.connect(endpoint: relay.endpoint, token: "fixture-token")
        let result = try await terminal.call("echo", ["value": 42])
        XCTAssertEqual(object(result["echo"])["value"] as? Int, 42)
        XCTAssertEqual((result["large"] as? String)?.count, 2 * 1024 * 1024)
        let notified = expectation(description: "notification")
        terminal.onNotification = { method, params in
            if method == "fixture/event", params["value"] as? Int == 7 { notified.fulfill() }
        }
        relay.broadcast(["method": "fixture/event", "params": ["value": 7]])
        await fulfillment(of: [notified], timeout: 3)
        let answered = expectation(description: "terminal answer")
        relay.onResponse = { body in if object(body["result"])["answer"] as? String == "yes" { answered.fulfill() } }
        terminal.onRequest = { id, _, _ in try? await terminal.respond(id, result: ["answer": "yes"]) }
        relay.broadcast(["id": "request", "method": "fixture/question", "params": [:]])
        await fulfillment(of: [answered], timeout: 3)
        // Stopping ends the terminals' connections (a close frame first, on Linux).
        relay.stop()
        let ended = try await pingPeer.ends()
        XCTAssertTrue(ended)
    }
    /// The Codex TUI's whole path to the relay, as `ymuxd` starts it on a PTY: the
    /// launcher runs `/bin/sh -c "exec <embeddedTerminalCommand>"`, the script (POSIX
    /// sh under /bin/sh on Linux, `zsh -f` on macOS) enters the workspace, reads the token
    /// and execs the Codex CLI, here a fake one that connects to `--remote` as Codex does
    /// and sends `initialize`.
    @MainActor func testEmbeddedCodexTerminalReachesTheRelay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux relay \(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let work = dir.appendingPathComponent("work space"), cli = dir.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try #"""
#!/usr/bin/env python3
import base64, json, os, socket, struct, sys
args = sys.argv[1:]
url = args[args.index('--remote') + 1]
token = os.environ[args[args.index('--remote-auth-token-env') + 1]]
host, port = url[len('ws://'):].split(':')
conn = socket.create_connection((host, int(port)), timeout=10)
conn.sendall(('GET / HTTP/1.1\r\nHost: %s:%s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
              'Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer %s\r\n\r\n'
              % (host, port, base64.b64encode(os.urandom(16)).decode(), token)).encode())
data = b''
while b'\r\n\r\n' not in data: data += conn.recv(4096)
head, data = data.split(b'\r\n\r\n', 1)
assert head.startswith(b'HTTP/1.1 101'), head
body, mask = json.dumps({'id': 1, 'method': 'initialize', 'params': {}}).encode(), os.urandom(4)
conn.sendall(bytes([0x81, 0x80 | len(body)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(body)))
def need(count):
    global data
    while len(data) < count: data += conn.recv(65536)
need(2); size, offset = data[1] & 127, 2
if size == 126: need(4); size, offset = struct.unpack('!H', data[2:4])[0], 4
need(offset + size)
print(json.dumps({'cwd': os.getcwd(), 'args': args, 'term': os.environ.get('TERM'), 'answer': json.loads(data[offset:offset + size])}))
"""#.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let record = HostRecord(endpoint: "ws://127.0.0.1:1", pid: 0, executable: cli.path, version: "test", instanceID: "test")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: dir.appendingPathComponent("host.json"))
        try "relay-token".write(to: dir.appendingPathComponent("host-token"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: dir); let fixture = try WebSocketFixture()
        try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
        defer { c.stopTerminalRelays(); c.client.disconnect(); withExtendedLifetime(fixture) {} }
        var session = Session(projectID: "meta", title: "Worker", workspace: work.path)
        session.threadID = "thread-1"; session.latestOutput = "Earlier work"; c.state.sessions = [session]
        try await c.prepareTerminalRelay(session.id)
        let command = try c.embeddedTerminalCommand(session.id)
        XCTAssertTrue(command.hasPrefix(CodexHost.scriptShell + " '"), command)
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", "exec " + command]
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": dir.path]
        let output = Pipe(); p.standardOutput = output; p.standardError = output
        try p.run()
        // Read off the main actor: the relay accepts there.
        let handle = output.fileHandleForReading
        let text = await Task.detached { String(decoding: handle.readDataToEndOfFile(), as: UTF8.self) }.value
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, text)
        let report = try XCTUnwrap(try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object, text)
        XCTAssertEqual((report["cwd"] as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, work.resolvingSymlinksInPath().path)
        XCTAssertEqual(report["args"] as? [String], ["resume", "--remote", try c.terminalEndpoint(session.id), "--remote-auth-token-env", "YMUX_CODEX_TOKEN", "thread-1"])
        XCTAssertEqual(report["term"] as? String, "xterm-256color")
        XCTAssertEqual(object(report["answer"])["id"] as? Int, 1)
        XCTAssertNotNil(object(report["answer"])["result"], text)
    }
}
