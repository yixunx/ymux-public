import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import YmuxCore

/// A private loopback peer exercises the real WebSocket client's framing and limits
/// (URLSession on macOS, `LoopbackWebSocket` on Linux).
final class WebSocketFixture {
    let process = Process()
    let output = Pipe()
    let endpoint: String
    init(dropTurns: Bool = false, delayTurns: Bool = false, drainResumes: Bool = false, threadLifecycle: Bool = false, dropStarts: Bool = false, dropSteers: Bool = false, delayStarts: Bool = false, resumedThread: Object? = nil, restoreOutcomes: [String: String] = [:], restoreDelay: Double = 0, methodLog: URL? = nil, pagedTurns: Bool = false, refusesTurnList: Bool = false, refusesTurns: Int = 0, startGate: URL? = nil, payloadLog: URL? = nil, interruptThreadStatus: String? = nil, turnOutcomesBeforeAcknowledgement: [String]? = nil, turnReplyID: String? = nil, endBeforeSteer: Bool = false) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", #"""
import socket, hashlib, base64, struct, json, sys, time, threading
server = socket.socket()
server.bind(('127.0.0.1', 0)); server.listen(1)
print(server.getsockname()[1], flush=True)
conn, _ = server.accept()
resumed = next((json.loads(arg[len('resume-json='):]) for arg in sys.argv if arg.startswith('resume-json=')), None)
restore_outcomes = next((json.loads(arg[len('restore-outcomes='):]) for arg in sys.argv if arg.startswith('restore-outcomes=')), {})
interrupt_status = next((arg[len('interrupt-status='):] for arg in sys.argv if arg.startswith('interrupt-status=')), None)
payload_log = next((arg[len('payload-log='):] for arg in sys.argv if arg.startswith('payload-log=')), None)
method_log = next((arg[len('method-log='):] for arg in sys.argv if arg.startswith('method-log=')), None)
def read(n):
    data = b''
    while len(data) < n:
        part = conn.recv(n - len(data))
        if not part: raise EOFError()
        data += part
    return data
header = b''
while not header.endswith(b'\r\n\r\n'): header += read(1)
key = next(line.split(b':', 1)[1].strip() for line in header.split(b'\r\n') if line.lower().startswith(b'sec-websocket-key:'))
accept = base64.b64encode(hashlib.sha1(key + b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest())
conn.sendall(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + b'\r\n\r\n')
restore_delay = next((float(arg[len('restore-delay='):]) for arg in sys.argv if arg.startswith('restore-delay=')), 0)
lock = threading.Lock()
refused_turns = [0]
turn_outcomes = next((json.loads(arg[len('turn-outcomes='):]) for arg in sys.argv if arg.startswith('turn-outcomes=')), None)
turn_reply_id = next((arg[len('turn-reply-id='):] for arg in sys.argv if arg.startswith('turn-reply-id=')), 'fixture-turn')
turn_count = 0
def send(data):
    with lock: send_now(data)
def send_now(data):
    prefix = bytes([0x81])
    if len(data) < 126: prefix += bytes([len(data)])
    elif len(data) < 65536: prefix += bytes([126]) + struct.pack('!H', len(data))
    else: prefix += bytes([127]) + struct.pack('!Q', len(data))
    conn.sendall(prefix + data)
try:
    while True:
        first, second = read(2)
        size = second & 127
        if size == 126: size = struct.unpack('!H', read(2))[0]
        elif size == 127: size = struct.unpack('!Q', read(8))[0]
        mask = read(4) if second & 128 else None
        data = read(size)
        if mask: data = bytes(value ^ mask[i % 4] for i, value in enumerate(data))
        if first & 15 == 8: break
        if first & 15 != 1: continue
        request = json.loads(data)
        if payload_log: open(payload_log, 'a').write(json.dumps(request) + '\n')
        if method_log: open(method_log, 'a').write(request.get('method', '') + ' ' + str(request.get('params', {}).get('threadId', '')) + '\n')
        if 'id' not in request: continue
        if request.get('method') == 'turn/interrupt':
            if interrupt_status == 'idle':
                send(json.dumps({'id': request['id'], 'result': {}}).encode())
            elif interrupt_status is not None:
                send(json.dumps({'id': request['id'], 'error': {'code': -32600, 'message': 'Fixture rejected the interrupt'}}).encode())
            continue
        if request.get('method') == 'thread/read' and interrupt_status is not None:
            thread = {'id': request['params']['threadId'], 'status': {'type': interrupt_status}, 'turns': []}
            send(json.dumps({'id': request['id'], 'result': {'thread': thread}}).encode())
            continue
        if request.get('method') in ['thread/read', 'thread/resume']:
            outcome = restore_outcomes.get(request.get('params', {}).get('threadId'))
            if outcome == 'drop': break
            if outcome in ['error', 'drain']:
                message = 'Server is draining; retry after reconnecting' if outcome == 'drain' else 'Fixture restoration failure'
                send(json.dumps({'id': request['id'], 'error': {'code': -32600, 'message': message}}).encode()); continue
        if request.get('method') == 'thread/resume' and 'drain' in sys.argv:
            send(json.dumps({'id': request['id'], 'error': {'code': -32600, 'message': 'Server is draining; retry after reconnecting'}}).encode()); continue
        if request.get('method') == 'thread/resume' and resumed is not None and 'paged' in sys.argv and request.get('params', {}).get('excludeTurns'):
            send(json.dumps({'id': request['id'], 'result': {'thread': dict(resumed, turns=[])}}).encode()); continue
        if request.get('method') == 'thread/turns/list' and resumed is not None and 'refuse-list' in sys.argv:
            send(json.dumps({'id': request['id'], 'error': {'code': -32601, 'message': 'Method not found'}}).encode()); continue
        if request.get('method') == 'thread/turns/list' and resumed is not None and 'paged' in sys.argv:
            params = request.get('params', {}); turns = resumed['turns'] if params.get('sortDirection') == 'asc' else list(reversed(resumed['turns']))
            start = int(params.get('cursor') or 0); end = start + int(params.get('limit') or 25)
            # As Codex: a summary is the first user message and the final agent message.
            view = params.get('itemsView') or 'summary'
            def shown(turn):
                items = turn.get('items', [])
                if view == 'full': return items
                if view == 'notLoaded': return []
                return [i for i in [next((i for i in items if i.get('type') == 'userMessage'), None), next((i for i in reversed(items) if i.get('type') == 'agentMessage'), None)] if i]
            page = [dict(turn, items=shown(turn), itemsView=view) for turn in turns[start:end]]
            send(json.dumps({'id': request['id'], 'result': {'data': page, 'nextCursor': str(end) if end < len(turns) else None}}).encode()); continue
        if request.get('method') == 'thread/items/list' and resumed is not None and 'paged' in sys.argv:
            params = request.get('params', {}); turn = next(t for t in resumed['turns'] if t['id'] == params.get('turnId'))
            items = turn.get('items', []) if params.get('sortDirection') != 'desc' else list(reversed(turn.get('items', [])))
            start = int(params.get('cursor') or 0); end = start + int(params.get('limit') or 25)
            entries = [{'turnId': turn['id'], 'item': item} for item in items[start:end]]
            send(json.dumps({'id': request['id'], 'result': {'data': entries, 'nextCursor': str(end) if end < len(items) else None}}).encode()); continue
        if request.get('method') == 'thread/resume' and resumed is not None:
            send(json.dumps({'id': request['id'], 'result': {'thread': resumed}}).encode()); continue
        if request.get('method') == 'model/list':
            send(json.dumps({'id': request['id'], 'result': {'data': [{'model': 'fixture-model', 'defaultReasoningEffort': 'low', 'isDefault': True, 'supportedReasoningEfforts': [{'reasoningEffort': 'low'}]}], 'nextCursor': None}}).encode()); continue
        if request.get('method') == 'thread/start' and 'drop-start' in sys.argv: break
        if request.get('method') == 'turn/start' and 'drop' in sys.argv: break
        if request.get('method') == 'turn/steer' and 'drop-steer' in sys.argv: break
        if request.get('method') == 'turn/steer' and 'end-before-steer' in sys.argv:
            params = request['params']
            turn = {'id': params['expectedTurnId'], 'status': 'completed', 'items': []}
            send(json.dumps({'method': 'turn/completed', 'params': {'threadId': params['threadId'], 'turn': turn}}).encode())
            send(json.dumps({'id': request['id'], 'error': {'code': -32600, 'message': 'No active turn'}}).encode()); continue
        if request.get('method') in ['turn/start', 'turn/steer']:
            refusals = next((int(arg[len('refuse-turns='):]) for arg in sys.argv if arg.startswith('refuse-turns=')), 0)
            if refusals > refused_turns[0]:
                refused_turns[0] += 1
                send(json.dumps({'id': request['id'], 'error': {'code': -32600, 'message': 'Fixture refused this turn'}}).encode()); continue
        if request.get('method') == 'turn/start' and 'delay' in sys.argv: time.sleep(0.2)
        if request.get('method') == 'thread/start' and 'delay-start' in sys.argv: time.sleep(0.2)
        # A gated thread/start waits until the test creates the gate file.
        gate = next((arg[len('start-gate='):] for arg in sys.argv if arg.startswith('start-gate=')), None)
        if request.get('method') == 'thread/start' and gate:
            import os
            while not os.path.exists(gate): time.sleep(0.01)
        if 'lifecycle' in sys.argv and request.get('method') in ['thread/start', 'thread/fork', 'thread/read', 'thread/resume']:
            method = request['method']; params = request.get('params', {})
            if method == 'thread/resume' and params.get('threadId') == 'blank-before-restart':
                send(json.dumps({'id': request['id'], 'error': {'code': -32600, 'message': 'no rollout found'}}).encode()); continue
            tid = 'forked-thread' if method == 'thread/fork' else 'replacement-thread' if method == 'thread/start' else params['threadId']
            reply = json.dumps({'id': request['id'], 'result': {'thread': {'id': tid, 'status': {'type': 'notLoaded' if tid == 'blank-before-restart' else 'idle'}, 'turns': []}, 'observed': params}}).encode()
            # A delayed restore answers from a timer, so concurrent requests overlap as on a real host.
            if restore_delay and method in ['thread/read', 'thread/resume']: threading.Timer(restore_delay, send, [reply]).start()
            else: send(reply)
            continue
        result = {'payload': 'x' * (2 * 1024 * 1024)} if request.get('method') == 'large' else {'turn': {'id': turn_reply_id}} if request.get('method') == 'turn/start' else {'alive': True}
        if request.get('method') == 'turn/start' and turn_outcomes is not None:
            turn_id = 'fixture-turn-' + str(turn_count + 1)
            if turn_count < len(turn_outcomes) and turn_outcomes[turn_count]:
                turn = {'id': turn_id, 'status': turn_outcomes[turn_count]}
                send(json.dumps({'method': 'turn/completed', 'params': {'threadId': request['params']['threadId'], 'turn': turn}}).encode())
            result = {'turn': {'id': turn_id}}
            turn_count += 1
        send(json.dumps({'id': request['id'], 'result': result}).encode())
except (EOFError, BrokenPipeError, ConnectionResetError): pass
conn.close(); server.close()
"""#] + (dropTurns ? ["drop"] : []) + (delayTurns ? ["delay"] : []) + (drainResumes ? ["drain"] : []) + (threadLifecycle ? ["lifecycle"] : []) + (dropStarts ? ["drop-start"] : []) + (dropSteers ? ["drop-steer"] : []) + (delayStarts ? ["delay-start"] : []) + (resumedThread.map { ["resume-json=" + jsonText($0)] } ?? [])
        if endBeforeSteer { process.arguments?.append("end-before-steer") }
        if refusesTurns > 0 { process.arguments?.append("refuse-turns=\(refusesTurns)") }
        if pagedTurns { process.arguments?.append("paged") }
        if refusesTurnList { process.arguments?.append("refuse-list") }
        process.arguments?.append("restore-outcomes=" + jsonText(restoreOutcomes))
        process.arguments?.append("restore-delay=\(restoreDelay)")
        if let turnOutcomesBeforeAcknowledgement { process.arguments?.append("turn-outcomes=" + jsonText(turnOutcomesBeforeAcknowledgement)) }
        if let turnReplyID { process.arguments?.append("turn-reply-id=" + turnReplyID) }
        if let payloadLog { process.arguments?.append("payload-log=" + payloadLog.path) }
        if let interruptThreadStatus { process.arguments?.append("interrupt-status=" + interruptThreadStatus) }
        if let methodLog { process.arguments?.append("method-log=" + methodLog.path) }
        if let startGate { process.arguments?.append("start-gate=" + startGate.path) }
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        output.fileHandleForWriting.closeFile()
        var bytes = Data()
        while bytes.count < 16 {
            let next = output.fileHandleForReading.readData(ofLength: 1)
            guard !next.isEmpty else { throw YmuxError.message("WebSocket fixture did not start") }
            if next == Data([10]) { break }; bytes.append(next)
        }
        guard let port = Int(String(decoding: bytes, as: UTF8.self)) else { throw YmuxError.message("Invalid fixture port") }
        endpoint = "ws://127.0.0.1:\(port)"
    }
    deinit { if process.isRunning { process.terminate() }; output.fileHandleForReading.closeFile() }
}

final class ConnectionRecoveryTests: XCTestCase {
    func testDefaultWebSocketLimitReproducesLargeMessageFailure() async throws {
        try skipOnLinux(.urlSessionWebSocket)
        let fixture = try WebSocketFixture()
        let socket = URLSession.shared.webSocketTask(with: URL(string: fixture.endpoint)!)
        defer { socket.cancel(with: .goingAway, reason: nil); withExtendedLifetime(fixture) {} }
        socket.resume()
        try await socket.send(.string(#"{"id":1,"method":"large"}"#))
        do { _ = try await socket.receive(); XCTFail("Default URLSession unexpectedly accepted a 2 MiB response") }
        catch { XCTAssertEqual((error as NSError).code, Int(EMSGSIZE)) }
    }
    @MainActor func testLargeResponseAndSubsequentCallsStayConnected() async throws {
        let fixture = try WebSocketFixture(); let client = RPCClient()
        defer { client.disconnect(); withExtendedLifetime(fixture) {} }
        try await client.connect(endpoint: fixture.endpoint, token: "fixture")
        let response = try await client.call("large")
        XCTAssertEqual((response["payload"] as? String)?.utf8.count, 2 * 1024 * 1024)
        let next = try await client.call("small")
        XCTAssertEqual(next["alive"] as? Bool, true)
        XCTAssertTrue(client.connected)
    }
    @MainActor func testStalledQuitIsBoundedAndPreservesRecoveryIdentity() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let c = try Coordinator(directory: dir)
            var session = Session(projectID: "fixture", title: "Uncertain worker", workspace: dir.path)
            session.threadID = "existing-thread"; session.activeTurn = "existing-turn"; session.activity = "Running"
            c.state.sessions = [session]
            let fixture = try WebSocketFixture()
            defer { c.client.disconnect(); withExtendedLifetime(fixture) {} }
            try await c.client.connect(endpoint: fixture.endpoint, token: "fixture")
            let start = Date()
            do { try await c.interruptForQuit(timeout: 0.15); XCTFail("Peer never acknowledges interruption") } catch {}
            XCTAssertLessThan(Date().timeIntervalSince(start), 1)
            try c.recordQuit()
            let saved = c.state.sessions[0]
            XCTAssertEqual(saved.threadID, session.threadID); XCTAssertEqual(saved.activeTurn, session.activeTurn)
            XCTAssertEqual(saved.activity, "Unknown"); XCTAssertTrue(saved.lastOutcome.contains("unknown"))
        }
        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.sessions[0].threadID, "existing-thread")
        XCTAssertEqual(restored.state.sessions[0].activeTurn, "existing-turn")
        XCTAssertTrue(restored.state.sessions[0].lastOutcome.contains("unknown"))
    }
    @MainActor func testDisconnectedQuitFailsPromptlyWithoutLosingTurn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir)
        var session = Session(projectID: "fixture", title: "Offline worker", workspace: dir.path)
        session.threadID = "saved-thread"; session.activeTurn = "saved-turn"; c.state.sessions = [session]
        let start = Date()
        do { try await c.interruptForQuit(); XCTFail("Disconnected interruption cannot succeed") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(c.state.sessions[0].activeTurn, "saved-turn")
    }
}
