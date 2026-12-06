import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import YmuxCore

/// A WebSocket client that writes exactly the bytes it's given and reads the server's
/// frames itself, for checking a server's side of the protocol. Its blocking reads and
/// writes run on its own queue, so the main actor, where the servers accept, stays free.
final class RawWebSocketPeer: @unchecked Sendable {
    private let fd: Int32
    private let queue = DispatchQueue(label: "ymux.test.raw-peer")
    private var buffer: [UInt8] = []
    struct Frame { var fin: Bool; var opcode: UInt8; var masked: Bool; var payload: [UInt8] }

    init(port: UInt16, timeout: Int = 5) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var value = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                #if canImport(Darwin)
                Darwin.connect(fd, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                posixConnect(fd, address, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard result == 0 else { throw YmuxError.message("connect failed") }  // deinit closes fd
    }
    deinit { LoopbackListener.close(fd) }

    /// An upgrade request with RFC 6455's sample key, whose accept value is known.
    static func request(token: String?, extra: [String] = []) -> [UInt8] {
        var lines = ["GET / HTTP/1.1", "Host: 127.0.0.1", "Upgrade: websocket", "Connection: Upgrade",
                     "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version: 13"]
        if let token { lines.append("Authorization: Bearer \(token)") }
        return Array((lines + extra).joined(separator: "\r\n").utf8) + Array("\r\n\r\n".utf8)
    }
    static let sampleAccept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="

    private func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { do { continuation.resume(returning: try body()) } catch { continuation.resume(throwing: error) } }
        }
    }
    func write(_ bytes: [UInt8]) async throws {
        try await run { [self] in
            var offset = 0
            while offset < bytes.count {
                let n = bytes.withUnsafeBytes { raw -> Int in
                    #if canImport(Darwin)
                    return Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                    #else
                    return posixSend(fd, raw.baseAddress! + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                    #endif
                }
                guard n > 0 else { throw YmuxError.message("write failed") }
                offset += n
            }
        }
    }
    /// Reads more bytes; false at end of stream (or a reset).
    private func fill() throws -> Bool {
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = recv(fd, &chunk, chunk.count, 0)
        if n > 0 { buffer += chunk[0..<n]; return true }
        if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { throw YmuxError.message("timed out") }
        return false
    }
    private func take(_ count: Int) throws -> [UInt8] {
        while buffer.count < count { guard try fill() else { throw YmuxError.message("closed") } }
        defer { buffer.removeFirst(count) }
        return Array(buffer[0..<count])
    }
    /// The response head, without the blank line.
    func head() async throws -> String {
        try await run { [self] in
            while true {
                if let range = buffer.firstRange(of: [13, 10, 13, 10]) {
                    defer { buffer.removeSubrange(..<range.upperBound) }
                    return String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                }
                guard try fill() else { throw YmuxError.message("closed before a response") }
            }
        }
    }
    func frame() async throws -> Frame {
        try await run { [self] in
            let head = try take(2)
            var length = Int(head[1] & 0x7F)
            if length == 126 { length = try take(2).reduce(0) { $0 << 8 | Int($1) } }
            else if length == 127 { length = try take(8).reduce(0) { $0 << 8 | Int($1) } }
            let mask = try head[1] & 0x80 != 0 ? take(4) : []
            var payload = try take(length)
            if !mask.isEmpty { for i in payload.indices { payload[i] ^= mask[i & 3] } }
            return Frame(fin: head[0] & 0x80 != 0, opcode: head[0] & 0x0F, masked: !mask.isEmpty, payload: payload)
        }
    }
    /// Whether the server ends the connection (after any frames still unread).
    func ends() async throws -> Bool {
        try await run { [self] in
            buffer.removeAll()
            while try fill() { buffer.removeAll() }
            return true
        }
    }
}

/// The POSIX WebSocket server (the Linux terminal relay's listener) against raw and
/// `LoopbackWebSocket` clients. Runs on macOS and Linux.
final class LoopbackWebSocketServerTests: XCTestCase {
    @MainActor private func makeServer(limit: Int = rpcMaximumMessageSize, echo: Bool = true) throws -> (LoopbackWebSocketServer, Received) {
        let server = try LoopbackWebSocketServer(maximumMessageSize: limit) { $0["authorization"] == "Bearer secret" }
        let received = Received()
        server.onConnection = { socket in
            received.sockets.append(socket)
            Task {
                do {
                    while true {
                        let data = try await socket.receive()
                        received.messages.append(data)
                        if echo { socket.enqueue(String(decoding: data, as: UTF8.self)) }
                    }
                } catch { received.errors.append(error.localizedDescription) }
            }
        }
        server.start()
        return (server, received)
    }
    @MainActor final class Received {
        var sockets: [LoopbackWebSocket] = []
        var messages: [Data] = []
        var errors: [String] = []
    }
    @MainActor private func eventually(_ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() { try? await Task.sleep(nanoseconds: 20_000_000) }
    }
    @MainActor private func upgraded(_ server: LoopbackWebSocketServer, alsoSending frames: [UInt8] = []) async throws -> RawWebSocketPeer {
        let peer = try RawWebSocketPeer(port: server.port)
        try await peer.write(RawWebSocketPeer.request(token: "secret") + frames)
        let head = try await peer.head()
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 101 Switching Protocols\r\n"), head)
        XCTAssertTrue(head.contains("Sec-WebSocket-Accept: \(RawWebSocketPeer.sampleAccept)"), head)
        return peer
    }

    func testHandshakeAnswers() {
        let request = String(decoding: RawWebSocketPeer.request(token: "secret").dropLast(4), as: UTF8.self)
        let authorize: ([String: String]) -> Bool = { $0["authorization"] == "Bearer secret" }
        let accepted = LoopbackWebSocket.answer(toRequest: request, authorize: authorize)
        XCTAssertTrue(accepted.accepted)
        XCTAssertEqual(accepted.response, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
        func status(_ head: String) -> String {
            let answer = LoopbackWebSocket.answer(toRequest: head, authorize: authorize)
            XCTAssertFalse(answer.accepted, head)
            return answer.response.components(separatedBy: "\r\n")[0]
        }
        XCTAssertEqual(status(request.replacingOccurrences(of: "Bearer secret", with: "Bearer wrong")), "HTTP/1.1 401 Unauthorized")
        XCTAssertEqual(status(String(decoding: RawWebSocketPeer.request(token: nil).dropLast(4), as: UTF8.self)), "HTTP/1.1 401 Unauthorized")
        XCTAssertEqual(status(request + "\r\nAuthorization: Bearer secret"), "HTTP/1.1 401 Unauthorized", "two Authorization fields")
        XCTAssertEqual(status(request.replacingOccurrences(of: "GET /", with: "POST /")), "HTTP/1.1 400 Bad Request")
        XCTAssertEqual(status(request.replacingOccurrences(of: "Upgrade: websocket", with: "Upgrade: h2c")), "HTTP/1.1 400 Bad Request")
        XCTAssertEqual(status(request.replacingOccurrences(of: "dGhlIHNhbXBsZSBub25jZQ==", with: "c2hvcnQ=")), "HTTP/1.1 400 Bad Request")
        XCTAssertEqual(status(request.replacingOccurrences(of: "Version: 13", with: "Version: 8")), "HTTP/1.1 426 Upgrade Required")
        // Header names and Connection tokens are case-insensitive; Connection may list more.
        let mixed = request.replacingOccurrences(of: "Connection: Upgrade", with: "connection: keep-alive, UPGRADE")
        XCTAssertTrue(LoopbackWebSocket.answer(toRequest: mixed, authorize: authorize).accepted)
    }

    @MainActor func testAWrongTokenIsRefusedWith401AndTheConnectionClosed() async throws {
        let (server, received) = try makeServer(); defer { server.stop() }
        let peer = try RawWebSocketPeer(port: server.port)
        try await peer.write(RawWebSocketPeer.request(token: "wrong"))
        let head = try await peer.head()
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 401 Unauthorized"), head)
        let ended = try await peer.ends()
        XCTAssertTrue(ended)
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(server.port)")!)
        request.setValue("Bearer nope", forHTTPHeaderField: "Authorization")
        do { _ = try await LoopbackWebSocket.connect(request); XCTFail("connected with a wrong token") }
        catch { XCTAssertTrue(error.localizedDescription.contains("401 Unauthorized"), error.localizedDescription) }
        XCTAssertTrue(received.sockets.isEmpty)
    }

    @MainActor func testMaskedMessagesRoundTripWithTheLoopbackClient() async throws {
        let (server, received) = try makeServer(); defer { server.stop() }
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(server.port)/")!)
        request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let client = try await LoopbackWebSocket.connect(request)
        defer { client.close() }
        for size in [5, 125, 126, 70_000, 3 * 1024 * 1024] {
            let text = String(repeating: "q", count: size)
            try await client.send(text)
            // The client refuses a masked frame, so the echo proves the server's are unmasked.
            let echoed = try await client.receive()
            XCTAssertEqual(echoed, Data(text.utf8))
        }
        XCTAssertEqual(received.messages.map(\.count), [5, 125, 126, 70_000, 3 * 1024 * 1024])
    }

    @MainActor func testFragmentsWithAPingBetweenThemAndFramesSentWithTheRequest() async throws {
        let (server, received) = try makeServer(); defer { server.stop() }
        // All in one write with the request: the server must keep what follows the head.
        let frames = LoopbackWebSocket.frame(opcode: 1, payload: Array("one ".utf8), fin: false)
            + LoopbackWebSocket.frame(opcode: 9, payload: Array("are you there".utf8))
            + LoopbackWebSocket.frame(opcode: 0, payload: Array("two ".utf8), fin: false)
            + LoopbackWebSocket.frame(opcode: 0, payload: Array("three".utf8))
        let peer = try await upgraded(server, alsoSending: frames)
        let pong = try await peer.frame()
        XCTAssertEqual(pong.opcode, 0xA); XCTAssertTrue(pong.fin); XCTAssertFalse(pong.masked)
        XCTAssertEqual(String(decoding: pong.payload, as: UTF8.self), "are you there")
        let echo = try await peer.frame()
        XCTAssertEqual(echo.opcode, 0x1); XCTAssertFalse(echo.masked)
        XCTAssertEqual(String(decoding: echo.payload, as: UTF8.self), "one two three")
        XCTAssertEqual(received.messages, [Data("one two three".utf8)])
        // A lone pong is ignored.
        try await peer.write(LoopbackWebSocket.frame(opcode: 0xA, payload: []) + LoopbackWebSocket.frame(opcode: 1, payload: Array("after".utf8)))
        let after = try await peer.frame()
        XCTAssertEqual(String(decoding: after.payload, as: UTF8.self), "after")
    }

    @MainActor func testAClientCloseIsAnsweredAndEndsTheConnection() async throws {
        let (server, received) = try makeServer(); defer { server.stop() }
        let peer = try await upgraded(server)
        try await peer.write(LoopbackWebSocket.frame(opcode: 8, payload: [0x03, 0xE8] + Array("bye".utf8)))
        let close = try await peer.frame()
        XCTAssertEqual(close.opcode, 0x8); XCTAssertFalse(close.masked)
        XCTAssertEqual(close.payload, [0x03, 0xE8])
        let ended = try await peer.ends()
        XCTAssertTrue(ended)
        await eventually { !received.errors.isEmpty }
        XCTAssertEqual(received.errors, ["The WebSocket client closed the connection (1000: bye)"])
    }

    @MainActor func testAnUnmaskedClientFrameClosesWithProtocolError() async throws {
        let (server, received) = try makeServer(); defer { server.stop() }
        let peer = try await upgraded(server)
        try await peer.write(LoopbackWebSocket.frame(opcode: 1, payload: Array("plain".utf8), masked: false))
        let close = try await peer.frame()
        XCTAssertEqual(close.opcode, 0x8); XCTAssertEqual(close.payload, [0x03, 0xEA], "1002")
        let ended = try await peer.ends()
        XCTAssertTrue(ended)
        await eventually { !received.errors.isEmpty }
        XCTAssertEqual(received.errors, ["The WebSocket client sent an unmasked frame"])
        XCTAssertTrue(received.messages.isEmpty)
    }

    @MainActor func testAMessageOverTheLimitClosesWithTooBig() async throws {
        let (server, received) = try makeServer(limit: 1024); defer { server.stop() }
        let peer = try await upgraded(server)
        try await peer.write(LoopbackWebSocket.frame(opcode: 1, payload: [UInt8](repeating: 0x61, count: 1024)))
        let echo = try await peer.frame()
        XCTAssertEqual(echo.payload.count, 1024, "exactly the limit is accepted")
        // Two fragments, each under the limit; the message isn't.
        try await peer.write(LoopbackWebSocket.frame(opcode: 1, payload: [UInt8](repeating: 0x61, count: 600), fin: false)
            + LoopbackWebSocket.frame(opcode: 0, payload: [UInt8](repeating: 0x61, count: 600)))
        let close = try await peer.frame()
        XCTAssertEqual(close.opcode, 0x8); XCTAssertEqual(close.payload, [0x03, 0xF1], "1009")
        let ended = try await peer.ends()
        XCTAssertTrue(ended)
        await eventually { !received.errors.isEmpty }
        XCTAssertEqual(received.messages.map(\.count), [1024])
        XCTAssertTrue(received.errors.first?.contains("exceeded") == true, "\(received.errors)")
    }

    @MainActor func testAnIncompleteHandshakeTimesOutAndStopRefusesNewConnections() async throws {
        let (server, received) = try makeServer()
        server.handshakeTimeout = 0.3
        let slow = try RawWebSocketPeer(port: server.port)
        try await slow.write(Array("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n".utf8))
        let start = Date()
        let ended = try await slow.ends()
        XCTAssertTrue(ended)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        let port = server.port
        server.stop()
        try await Task.sleep(nanoseconds: 200_000_000)  // the listener closes on the main queue
        XCTAssertThrowsError(try RawWebSocketPeer(port: port), "still listening after stop")
        XCTAssertTrue(received.sockets.isEmpty)
    }

    @MainActor func testClosingTheServerEndSendsGoingAway() async throws {
        let (server, received) = try makeServer(); defer { server.stop() }
        let peer = try await upgraded(server)
        await eventually { !received.sockets.isEmpty }
        received.sockets.first?.close()
        let close = try await peer.frame()
        XCTAssertEqual(close.opcode, 0x8); XCTAssertEqual(close.payload, [0x03, 0xE9], "1001")
        let ended = try await peer.ends()
        XCTAssertTrue(ended)
    }
}
