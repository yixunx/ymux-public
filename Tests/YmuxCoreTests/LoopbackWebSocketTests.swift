import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import YmuxCore

/// The portable WebSocket client against a small Python server that checks what the
/// client sends and plays one scenario. Runs on macOS and Linux.
final class LoopbackWebSocketTests: XCTestCase {
    /// Starts the server for `scenario`; its log lines (what it saw) come back from `log()`.
    final class Server {
        let process = Process(), output = Pipe(), log: URL
        let endpoint: String
        init(_ scenario: String) throws {
            log = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-ws-\(UUID().uuidString).log")
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-u", "-c", #"""
import socket, hashlib, base64, struct, sys
scenario, log = sys.argv[1], open(sys.argv[2], 'w', buffering=1)
server = socket.socket(); server.bind(('127.0.0.1', 0)); server.listen(1)
print(server.getsockname()[1], flush=True)
conn, _ = server.accept()
def read(n):
    data = b''
    while len(data) < n:
        part = conn.recv(n - len(data))
        if not part: raise EOFError()
        data += part
    return data
def frame(opcode, data, fin=True):
    head = bytes([(0x80 if fin else 0) | opcode])
    if len(data) < 126: head += bytes([len(data)])
    elif len(data) < 65536: head += bytes([126]) + struct.pack('!H', len(data))
    else: head += bytes([127]) + struct.pack('!Q', len(data))
    return head + data
def receive():
    first, second = read(2)
    size = second & 127
    if size == 126: size = struct.unpack('!H', read(2))[0]
    elif size == 127: size = struct.unpack('!Q', read(8))[0]
    if not second & 128: log.write('UNMASKED\n')
    mask = read(4) if second & 128 else b'\0\0\0\0'
    data = bytes(v ^ mask[i % 4] for i, v in enumerate(read(size)))
    return first & 15, data
header = b''
while not header.endswith(b'\r\n\r\n'): header += read(1)
lines = header.decode().split('\r\n')
log.write('REQUEST ' + lines[0] + '\n')
for line in lines[1:]:
    if line.lower().startswith('authorization:') or line.lower().startswith('sec-websocket-version:'): log.write(line + '\n')
key = next(l.split(':', 1)[1].strip() for l in lines if l.lower().startswith('sec-websocket-key:'))
accept = base64.b64encode(hashlib.sha1((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
if scenario == 'unauthorized':
    conn.sendall(b'HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n'); sys.exit()
if scenario == 'bad-accept': accept = base64.b64encode(b'x' * 20).decode()
# The first frame comes in the same write as the response head.
conn.sendall(('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + '\r\n\r\n').encode() + frame(1, b'hello'))
try:
    if scenario == 'fragments':
        # A text message in three fragments with a ping between them, then a binary message.
        conn.sendall(frame(1, b'one ', False) + frame(9, b'are you there') + frame(0, b'two ', False) + frame(0, b'three'))
        conn.sendall(frame(2, bytes([0, 1, 2])))
        opcode, data = receive(); log.write('GOT %d %s\n' % (opcode, data.decode()))
    elif scenario == 'echo':
        while True:
            opcode, data = receive()
            if opcode == 8: log.write('CLOSE %d\n' % struct.unpack('!H', data[:2])[0]); conn.sendall(frame(8, data[:2])); break
            log.write('GOT %d %d\n' % (opcode, len(data)))
            conn.sendall(frame(1, data))
    elif scenario == 'oversize':
        conn.sendall(frame(1, b'y' * 2048))
        opcode, data = receive(); log.write('CLOSE %d\n' % struct.unpack('!H', data[:2])[0])
    elif scenario == 'server-close':
        conn.sendall(frame(8, struct.pack('!H', 1000) + b'bye'))
        opcode, data = receive(); log.write('CLOSE REPLY %d %d\n' % (opcode, struct.unpack('!H', data[:2])[0]))
    elif scenario == 'client-close':
        opcode, data = receive(); log.write('CLOSE %d %d\n' % (opcode, struct.unpack('!H', data[:2])[0]))
    log.write('END\n')
    conn.recv(1)
except (EOFError, ConnectionResetError, BrokenPipeError): log.write('EOF\n')
"""#, scenario, log.path]
            process.standardOutput = output; process.standardError = FileHandle.nullDevice
            try process.run()
            output.fileHandleForWriting.closeFile()
            var line = ""
            while true {
                let next = output.fileHandleForReading.readData(ofLength: 1)
                guard !next.isEmpty, next != Data([10]) else { break }
                line += String(decoding: next, as: UTF8.self)
            }
            guard let port = Int(line) else { throw YmuxError.message("server did not start") }
            endpoint = "ws://127.0.0.1:\(port)/path?x=1"
        }
        func lines(waitingFor marker: String? = nil) -> [String] {
            let deadline = Date().addingTimeInterval(5)
            while true {
                let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                if marker.map({ text.contains($0) }) ?? true || Date() > deadline { return text.split(separator: "\n").map(String.init) }
                usleep(20_000)
            }
        }
        deinit { if process.isRunning { process.terminate() }; try? FileManager.default.removeItem(at: log) }
    }
    private func request(_ server: Server) -> URLRequest {
        var request = URLRequest(url: URL(string: server.endpoint)!)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        return request
    }

    func testSHA1AndTheHandshakeAcceptValue() {
        let hex = PortableSHA1.hash(Array("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(hex, "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(PortableSHA1.hash(Array(String(repeating: "a", count: 1000).utf8)).count, 20)
        // RFC 6455's own example.
        XCTAssertEqual(LoopbackWebSocket.acceptValue(for: "dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testFramesAreMaskedWithTheRightLengthEncoding() {
        for (count, headerLength) in [(5, 2), (125, 2), (126, 4), (65535, 4), (65536, 10)] {
            let payload = [UInt8](repeating: 0x41, count: count)
            let frame = LoopbackWebSocket.frame(opcode: 1, payload: payload)
            XCTAssertEqual(frame[0], 0x81)
            XCTAssertEqual(frame[1] & 0x80, 0x80, "masked")
            XCTAssertEqual(frame.count, headerLength + 4 + count)
            let mask = Array(frame[headerLength..<headerLength + 4])
            XCTAssertEqual(frame[(headerLength + 4)...].enumerated().map { $0.element ^ mask[$0.offset & 3] }, payload)
        }
    }

    func testHandshakeFragmentsPingsAndBinaryMessages() async throws {
        let server = try Server("fragments")
        let socket = try await LoopbackWebSocket.connect(request(server))
        defer { socket.close() }
        let first = try await socket.receive()
        XCTAssertEqual(String(decoding: first, as: UTF8.self), "hello", "a frame that arrived with the handshake response")
        let text = try await socket.receive()
        XCTAssertEqual(String(decoding: text, as: UTF8.self), "one two three")
        let binary = try await socket.receive()
        XCTAssertEqual(binary, Data([0, 1, 2]))
        let log = server.lines(waitingFor: "GOT")
        XCTAssertEqual(log.first, "REQUEST GET /path?x=1 HTTP/1.1")
        XCTAssertTrue(log.contains("Authorization: Bearer secret"), "\(log)")
        XCTAssertTrue(log.contains("Sec-WebSocket-Version: 13"), "\(log)")
        XCTAssertTrue(log.contains("GOT 10 are you there"), "the ping is answered with a pong carrying its data: \(log)")
        XCTAssertFalse(log.contains("UNMASKED"))
    }

    func testLargeMessagesBothWaysAndAGoingAwayClose() async throws {
        let server = try Server("echo")
        let socket = try await LoopbackWebSocket.connect(request(server))
        _ = try await socket.receive()
        for size in [10, 200, 70_000, 3 * 1024 * 1024] {
            let text = String(repeating: "z", count: size)
            try await socket.send(text)
            let echoed = try await socket.receive()
            XCTAssertEqual(echoed.count, size)
        }
        socket.close()
        let log = server.lines(waitingFor: "CLOSE")
        XCTAssertTrue(log.contains("CLOSE 1001"), "\(log)")
        XCTAssertFalse(log.contains("UNMASKED"))
        do { try await socket.send("after close"); XCTFail("sent after close") } catch {}
    }

    func testAMessageOverTheLimitClosesWithTooBig() async throws {
        let server = try Server("oversize")
        let socket = try await LoopbackWebSocket.connect(request(server), maximumMessageSize: 1024)
        _ = try await socket.receive()
        do { _ = try await socket.receive(); XCTFail("accepted a message over the limit") }
        catch { XCTAssertTrue(error.localizedDescription.contains("exceeded"), error.localizedDescription) }
        XCTAssertTrue(server.lines(waitingFor: "CLOSE").contains("CLOSE 1009"))
    }

    func testTheServerClosingIsAnsweredAndEndsReceiving() async throws {
        let server = try Server("server-close")
        let socket = try await LoopbackWebSocket.connect(request(server))
        _ = try await socket.receive()
        do { _ = try await socket.receive(); XCTFail("received after a close") }
        catch { XCTAssertTrue(error.localizedDescription.contains("closed the connection (1000: bye)"), error.localizedDescription) }
        XCTAssertTrue(server.lines(waitingFor: "CLOSE REPLY").contains("CLOSE REPLY 8 1000"))
    }

    func testClosingWakesAWaitingReceive() async throws {
        let server = try Server("client-close")
        let socket = try await LoopbackWebSocket.connect(request(server))
        _ = try await socket.receive()
        let waiting = Task { try await socket.receive() }
        try await Task.sleep(nanoseconds: 200_000_000)
        socket.close()
        do { _ = try await waiting.value; XCTFail("a receive outlived close") } catch {}
        XCTAssertTrue(server.lines(waitingFor: "CLOSE").contains("CLOSE 8 1001"))
    }

    func testRefusedAndInvalidHandshakesFail() async throws {
        let refused = try Server("unauthorized")
        do { _ = try await LoopbackWebSocket.connect(request(refused)); XCTFail("connected despite 401") }
        catch { XCTAssertTrue(error.localizedDescription.contains("401 Unauthorized"), error.localizedDescription) }
        let forged = try Server("bad-accept")
        do { _ = try await LoopbackWebSocket.connect(request(forged)); XCTFail("accepted a wrong Sec-WebSocket-Accept") }
        catch { XCTAssertTrue(error.localizedDescription.contains("invalid"), error.localizedDescription) }
        do { _ = try await LoopbackWebSocket.connect(URLRequest(url: URL(string: "ws://example.com:80")!)); XCTFail("left loopback") } catch {}
    }

    /// RPCClient on the loopback client against the Codex-like fixture, on macOS too.
    @MainActor func testRPCClientOverTheLoopbackClient() async throws {
        let fixture = try WebSocketFixture(); let client = RPCClient()
        client.openSocket = { try await LoopbackWebSocket.connect($0) }
        defer { client.disconnect(); withExtendedLifetime(fixture) {} }
        try await client.connect(endpoint: fixture.endpoint, token: "fixture")
        let response = try await client.call("large")
        XCTAssertEqual((response["payload"] as? String)?.utf8.count, 2 * 1024 * 1024)
        let next = try await client.call("small")
        XCTAssertEqual(next["alive"] as? Bool, true)
        XCTAssertTrue(client.connected)
    }
}
