import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// One WebSocket connection carrying `RPCClient`'s JSON-RPC text messages.
protocol RPCSocket: AnyObject, Sendable {
    func send(_ text: String) async throws
    /// The next whole data or text message.
    func receive() async throws -> Data
    /// Ends the connection (going away); a pending `receive` fails.
    func close()
}

/// The largest message either client accepts: thread resume responses and tool-output
/// notifications can exceed URLSession's default (1 MiB); keep a finite ceiling. A larger
/// message ends the whole connection: URLSession fails it with EMSGSIZE ("Message too
/// long"). So ymux asks Codex only for bounded pages of a thread's history (#237, #445).
let rpcMaximumMessageSize = 64 * 1024 * 1024

/// macOS: Foundation's WebSocket client, as ymux always used.
final class URLSessionRPCSocket: RPCSocket, @unchecked Sendable {
    let task: URLSessionWebSocketTask
    init(_ request: URLRequest, maximumMessageSize: Int = rpcMaximumMessageSize) {
        task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = maximumMessageSize
        task.resume()
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> Data {
        while true {
            switch try await task.receive() {
            case .data(let data): return data
            case .string(let text): return Data(text.utf8)
            @unknown default: continue
            }
        }
    }
    func close() { task.cancel(with: .goingAway, reason: nil) }
}

/// A WebSocket connection (RFC 6455) between loopback peers, over a POSIX socket: the
/// client end, or the server end that `LoopbackWebSocketServer` accepts.
///
/// Linux uses the client for the Codex app-server: Foundation's `URLSessionWebSocketTask`
/// needs a libcurl with WebSocket support, and Ubuntu 22.04's 7.81 has none, so it fails
/// at run time. macOS keeps URLSession; this builds there too so the tests cover it on
/// both. The server end is the Linux terminal relay's (`TerminalRelay`).
///
/// Only what ymux needs: `ws://127.0.0.1` with extra headers, text messages out (masked
/// from a client, as the protocol requires, and unmasked from a server), text or binary
/// messages in, fragmented or not, up to 64 MiB; pings are answered, and a close is
/// answered and ends the connection. No extensions, subprotocols or TLS. Reads run on
/// their own queue and writes on another, both blocking.
final class LoopbackWebSocket: RPCSocket, @unchecked Sendable {
    /// Which end this is. A client masks every frame it sends and a server none; each
    /// closes the connection on a frame from the other that breaks this (RFC 6455 5.1).
    enum Role: Sendable { case client, server }
    let role: Role
    private let fd: Int32
    private let reads = DispatchQueue(label: "ymux.websocket.read")
    private let writes = DispatchQueue(label: "ymux.websocket.write")
    /// Bytes read past the handshake or the last frame (reads queue only).
    private var buffer: [UInt8] = []
    private let state = NSLock()
    private var closing = false
    let maximumMessageSize: Int
    /// The other end, for error messages.
    private var peer: String { role == .client ? "server" : "client" }

    /// Owns `fd`, a connected stream socket in blocking mode, from here on: deinit closes it.
    private init(fd: Int32, role: Role, maximumMessageSize: Int) {
        self.fd = fd; self.role = role; self.maximumMessageSize = maximumMessageSize
        #if os(Linux)
        _ = ignoreBrokenPipes
        #endif
        var on: Int32 = 1
        setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        #if canImport(Darwin)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }
    deinit { Glibc_or_Darwin_close(fd) }

    /// Connects and completes the opening handshake, off the caller's thread.
    static func connect(_ request: URLRequest, maximumMessageSize: Int = rpcMaximumMessageSize, timeout: TimeInterval = 10) async throws -> LoopbackWebSocket {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do { continuation.resume(returning: try Self.open(request, maximumMessageSize: maximumMessageSize, timeout: timeout)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Connects and completes the opening handshake as a client; blocks.
    static func open(_ request: URLRequest, maximumMessageSize: Int = rpcMaximumMessageSize, timeout: TimeInterval = 10) throws -> LoopbackWebSocket {
        guard let url = request.url, url.scheme == "ws", url.host == "127.0.0.1", let port = url.port, (1...65535).contains(port) else {
            throw YmuxError.message("Only a ws://127.0.0.1:<port> WebSocket is supported")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw YmuxError.message("Socket allocation failed") }
        let connection = LoopbackWebSocket(fd: fd, role: .client, maximumMessageSize: maximumMessageSize)
        try setTimeout(fd, timeout)
        try connectLoopback(fd, port: UInt16(port))
        try connection.handshake(request, url: url, port: port)
        try setTimeout(fd, 0)  // from now on reads wait for as long as the server is quiet
        return connection
    }

    /// Answers the opening handshake on `fd`, a connection accepted on a loopback listener,
    /// as the server, and owns `fd` from here on; blocks for at most `timeout`. `authorize`
    /// sees the request's headers, names lowercased. A request it refuses, or one that isn't
    /// a WebSocket upgrade, is answered with the refusal (`answer(toRequest:authorize:)`)
    /// and the connection closed.
    static func serve(_ fd: Int32, maximumMessageSize: Int = rpcMaximumMessageSize, timeout: TimeInterval = 10,
                      authorize: ([String: String]) -> Bool) throws -> LoopbackWebSocket {
        // A listener's nonblocking mode is inherited on macOS (not on Linux).
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        let connection = LoopbackWebSocket(fd: fd, role: .server, maximumMessageSize: maximumMessageSize)
        try setTimeout(fd, timeout)
        let head = try connection.readHead()
        let (response, accepted) = answer(toRequest: head, authorize: authorize)
        try connection.writeAll(Array(response.utf8))
        guard accepted else { throw YmuxError.message("Refused a WebSocket connection: \(response.components(separatedBy: "\r\n")[0])") }
        try setTimeout(fd, 0)  // from now on reads wait for as long as the client is quiet
        return connection
    }

    private static func setTimeout(_ fd: Int32, _ seconds: TimeInterval) throws {
        var value = timeval(tv_sec: Int(seconds), tv_usec: suseconds_t((seconds - seconds.rounded(.down)) * 1_000_000))
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw YmuxError.message("Can't set the WebSocket timeout: \(String(cString: strerror(errno)))")
        }
    }

    private static func connectLoopback(_ fd: Int32, port: UInt16) throws {
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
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
        guard result == 0 else { throw YmuxError.message("Can't connect to 127.0.0.1:\(port): \(String(cString: strerror(errno)))") }
    }

    // MARK: Opening handshake

    private func handshake(_ request: URLRequest, url: URL, port: Int) throws {
        var nonce = [UInt8](repeating: 0, count: 16)
        var random = SystemRandomNumberGenerator()
        for i in nonce.indices { nonce[i] = random.next() }
        let key = Data(nonce).base64EncodedString()
        var target = url.path.isEmpty ? "/" : url.path
        if let query = url.query { target += "?" + query }
        var lines = ["GET \(target) HTTP/1.1", "Host: 127.0.0.1:\(port)", "Upgrade: websocket", "Connection: Upgrade",
                     "Sec-WebSocket-Key: \(key)", "Sec-WebSocket-Version: 13"]
        let reserved: Set<String> = ["host", "upgrade", "connection", "sec-websocket-key", "sec-websocket-version"]
        for (name, value) in (request.allHTTPHeaderFields ?? [:]).sorted(by: { $0.key < $1.key }) where !reserved.contains(name.lowercased()) {
            guard !name.contains(where: { $0 == "\r" || $0 == "\n" || $0 == ":" }), !value.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw YmuxError.message("Invalid WebSocket header \(name)")
            }
            lines.append("\(name): \(value)")
        }
        try writeAll(Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))
        try Self.checkResponse(try readHead(), key: key)
    }

    /// The other end's handshake head, up to the blank line; anything after it is already frames.
    private func readHead() throws -> String {
        let end: [UInt8] = [13, 10, 13, 10]
        while true {
            if let range = buffer.firstRange(of: end) {
                let head = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                buffer.removeSubrange(..<range.upperBound)
                return head
            }
            guard buffer.count < 16 * 1024 else { throw YmuxError.message("The WebSocket \(peer)'s handshake is too long") }
            try fill()
        }
    }

    /// The header fields of a handshake head, names lowercased; a repeated field's values
    /// are joined with commas, as HTTP combines them.
    private static func fields(_ lines: ArraySlice<String>) -> [String: String] {
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { $0 + ", " + value } ?? value
        }
        return headers
    }

    /// Accepts only `101` with the matching `Sec-WebSocket-Accept` and no extension.
    static func checkResponse(_ head: String, key: String) throws {
        let lines = head.components(separatedBy: "\r\n")
        let status = lines.first?.split(separator: " ", maxSplits: 2) ?? []
        guard status.count >= 2, status[0].hasPrefix("HTTP/1."), status[1] == "101" else {
            throw YmuxError.message("The WebSocket server refused the connection: \(lines.first ?? "no response")")
        }
        let headers = fields(lines.dropFirst())
        guard headers["upgrade"]?.lowercased() == "websocket", headers["connection"]?.lowercased().contains("upgrade") == true,
              headers["sec-websocket-accept"] == acceptValue(for: key) else {
            throw YmuxError.message("The WebSocket handshake response is invalid")
        }
        guard headers["sec-websocket-extensions"] == nil else { throw YmuxError.message("The WebSocket server chose an extension ymux didn't offer") }
    }

    /// A server's answer to the request `head` (without the blank line): `101` with the
    /// `Sec-WebSocket-Accept` for its key, or a refusal: `400` for a request that isn't a
    /// version-13 WebSocket upgrade (`426` for another version), `401` when `authorize`
    /// refuses its headers. Extensions and subprotocols it asks for are never chosen.
    static func answer(toRequest head: String, authorize: ([String: String]) -> Bool) -> (response: String, accepted: Bool) {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines.first?.split(separator: " ", omittingEmptySubsequences: false) ?? []
        let headers = fields(lines.dropFirst())
        func tokens(_ name: String) -> [String] {
            (headers[name] ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        func refuse(_ status: String, _ extra: String = "") -> (String, Bool) {
            ("HTTP/1.1 \(status)\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n", false)
        }
        guard request.count == 3, request[0] == "GET", request[2] == "HTTP/1.1",
              tokens("upgrade").contains("websocket"), tokens("connection").contains("upgrade"),
              let key = headers["sec-websocket-key"], Data(base64Encoded: key)?.count == 16 else { return refuse("400 Bad Request") }
        guard headers["sec-websocket-version"] == "13" else { return refuse("426 Upgrade Required", "Sec-WebSocket-Version: 13\r\n") }
        guard authorize(headers) else { return refuse("401 Unauthorized") }
        return ("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptValue(for: key))\r\n\r\n", true)
    }
    static func acceptValue(for key: String) -> String {
        Data(PortableSHA1.hash(Array((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    }

    // MARK: Reading (reads queue)

    /// Reads whatever is available into `buffer`.
    private func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 { buffer.append(contentsOf: chunk[0..<n]); return }
            if n == 0 { throw YmuxError.message("The WebSocket connection closed") }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { throw YmuxError.message("The WebSocket \(peer) didn't answer in time") }
            throw YmuxError.message("The WebSocket connection failed: \(String(cString: strerror(errno)))")
        }
    }
    private func take(_ count: Int) throws -> [UInt8] {
        while buffer.count < count { try fill() }
        let bytes = Array(buffer[0..<count]); buffer.removeFirst(count)
        return bytes
    }
    /// The next `count` bytes of a frame's payload, unmasked with `mask` when it has one.
    private func takePayload(_ count: Int, mask: [UInt8]) throws -> [UInt8] {
        var bytes = try take(count)
        if !mask.isEmpty { for i in bytes.indices { bytes[i] ^= mask[i & 3] } }
        return bytes
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            reads.async { [self] in
                do { continuation.resume(returning: try readMessage()) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func readMessage() throws -> Data {
        var message: [UInt8] = [], started = false
        while true {
            let head = try take(2)
            let fin = head[0] & 0x80 != 0, opcode = head[0] & 0x0F, masked = head[1] & 0x80 != 0
            guard head[0] & 0x70 == 0 else { throw fail(1002, "The WebSocket \(peer) set reserved bits") }
            guard masked == (role == .server) else {
                throw fail(1002, masked ? "The WebSocket server masked a frame" : "The WebSocket client sent an unmasked frame")
            }
            var length = UInt64(head[1] & 0x7F)
            if length == 126 { length = try take(2).reduce(0) { $0 << 8 | UInt64($1) } }
            else if length == 127 { length = try take(8).reduce(0) { $0 << 8 | UInt64($1) } }
            let mask = try masked ? take(4) : []
            if opcode >= 0x8 {
                // Control frames: at most 125 bytes, never fragmented, may come between fragments.
                guard fin, length <= 125 else { throw fail(1002, "The WebSocket \(peer) sent an invalid control frame") }
                let payload = try takePayload(Int(length), mask: mask)
                switch opcode {
                case 0x9: sendFrame(opcode: 0xA, payload: payload)
                case 0xA: break
                case 0x8:
                    let code = payload.count >= 2 ? Int(payload[0]) << 8 | Int(payload[1]) : 1005
                    sendFrame(opcode: 0x8, payload: Array(payload.prefix(2)))  // the closing handshake
                    finishWrites()
                    let reason = payload.count > 2 ? ": " + String(decoding: payload[2...], as: UTF8.self) : ""
                    throw YmuxError.message("The WebSocket \(peer) closed the connection (\(code)\(reason))")
                default: throw fail(1002, "The WebSocket \(peer) sent an unknown control frame")
                }
                continue
            }
            switch opcode {
            case 0x0: guard started else { throw fail(1002, "The WebSocket \(peer) sent a continuation without a message") }
            case 0x1, 0x2: guard !started else { throw fail(1002, "The WebSocket \(peer) started a message inside another") }; started = true
            default: throw fail(1002, "The WebSocket \(peer) sent an unknown frame")
            }
            guard UInt64(message.count) + length <= UInt64(maximumMessageSize) else {
                throw fail(1009, "A WebSocket message exceeded \(maximumMessageSize / 1024 / 1024) MiB")
            }
            message += try takePayload(Int(length), mask: mask)
            if fin { return Data(message) }
        }
    }
    /// Closes with `code` for a protocol problem and returns the error to throw.
    private func fail(_ code: Int, _ text: String) -> Error {
        sendFrame(opcode: 0x8, payload: [UInt8(code >> 8), UInt8(code & 0xFF)])
        finishWrites()
        return YmuxError.message(text)
    }

    // MARK: Writing (writes queue)

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueue(text) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }
    /// Queues a text message and returns at once: messages go out in the order they're
    /// queued. `completion` runs on the writes queue, with the error when it wasn't sent.
    func enqueue(_ text: String, completion: @escaping @Sendable (Error?) -> Void = { _ in }) {
        let frame = Self.frame(opcode: 0x1, payload: Array(text.utf8), masked: role == .client)
        writes.async { [self] in
            guard !isClosing else { return completion(YmuxError.message("The WebSocket connection closed")) }
            do { try writeAll(frame); completion(nil) } catch { completion(error) }
        }
    }
    func close() {
        guard markClosing() else { return }
        let frame = Self.frame(opcode: 0x8, payload: [0x03, 0xE9], masked: role == .client)  // 1001, going away
        writes.async { [self] in
            try? writeAll(frame)
            _ = shutdown(fd, Int32(SHUT_RDWR))  // wakes a read waiting on the socket
        }
    }
    private var isClosing: Bool { state.withLock { closing } }
    private func markClosing() -> Bool { state.withLock { defer { closing = true }; return !closing } }
    /// A control frame from the reads queue (pong, close), unless the connection is closing.
    private func sendFrame(opcode: UInt8, payload: [UInt8]) {
        let frame = Self.frame(opcode: opcode, payload: payload, masked: role == .client)
        writes.async { [self] in if !isClosing || opcode == 0x8 { try? writeAll(frame) } }
    }
    /// After a close frame: no more writes, and the socket is shut once it's sent.
    private func finishWrites() {
        _ = markClosing()
        writes.async { [self] in _ = shutdown(fd, Int32(SHUT_RDWR)) }
    }

    /// One frame: final unless `fin` is false (a fragment), and masked as a client's must
    /// be unless `masked` is false, as a server's must be.
    static func frame(opcode: UInt8, payload: [UInt8], masked: Bool = true, fin: Bool = true) -> [UInt8] {
        var frame: [UInt8] = [(fin ? 0x80 : 0) | opcode]
        let bit: UInt8 = masked ? 0x80 : 0
        switch payload.count {
        case ..<126: frame.append(bit | UInt8(payload.count))
        case ..<65536: frame += [bit | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        default: frame.append(bit | 127); for shift in stride(from: 56, through: 0, by: -8) { frame.append(UInt8(truncatingIfNeeded: UInt64(payload.count) >> UInt64(shift))) }
        }
        guard masked else { return frame + payload }
        var random = SystemRandomNumberGenerator()
        let mask: [UInt8] = (0..<4).map { _ in random.next() }
        frame += mask
        frame.reserveCapacity(frame.count + payload.count)
        for (i, byte) in payload.enumerated() { frame.append(byte ^ mask[i & 3]) }
        return frame
    }
    private func writeAll(_ bytes: [UInt8]) throws {
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { raw -> Int in
                #if canImport(Darwin)
                return Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                #else
                return posixSend(fd, raw.baseAddress! + offset, raw.count - offset, Int32(MSG_NOSIGNAL))
                #endif
            }
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            throw YmuxError.message("The WebSocket connection failed: \(String(cString: strerror(errno)))")
        }
    }
}

private func Glibc_or_Darwin_close(_ fd: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(fd)
    #else
    _ = posixClose(fd)
    #endif
}

/// SHA-1 (FIPS 180-4), only for the WebSocket handshake's `Sec-WebSocket-Accept`
/// check, which the protocol defines with it. Never used for security.
enum PortableSHA1 {
    static func hash(_ data: [UInt8]) -> [UInt8] {
        var message = data
        let bitLength = UInt64(message.count) &* 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { message.append(UInt8(truncatingIfNeeded: bitLength >> UInt64(shift))) }
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var w = [UInt32](repeating: 0, count: 80)
        for chunk in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let j = chunk + i * 4
                w[i] = UInt32(message[j]) << 24 | UInt32(message[j + 1]) << 16 | UInt32(message[j + 2]) << 8 | UInt32(message[j + 3])
            }
            for i in 16..<80 { let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]; w[i] = x << 1 | x >> 31 }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for i in 0..<80 {
                let f: UInt32, k: UInt32
                switch i {
                case ..<20: f = (b & c) | (~b & d); k = 0x5A827999
                case ..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case ..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let t = (a << 5 | a >> 27) &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = b << 30 | b >> 2; b = a; a = t
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }
        return h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(24 - $0 * 8)) } }
    }
}
