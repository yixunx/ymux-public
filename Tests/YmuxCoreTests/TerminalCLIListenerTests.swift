#if canImport(Network)
import XCTest
import Darwin
@testable import YmuxCore

/// #485: the terminal CLIs' loopback listener accepts, reads, parses and answers on a queue of its
/// own; only the answer runs on the main actor. The protocol is the one the plugins already
/// installed speak: one `POST /<target>/<operation>` per connection, answered as JSON, then closed.
final class TerminalCLIListenerTests: XCTestCase {
    /// Sends `parts` on a new connection, `pause` apart, and reads until the server closes it.
    private static func exchange(_ endpoint: String, _ parts: [Data], pause: TimeInterval = 0) -> Data? {
        let port = UInt16(endpoint.split(separator: ":").last.flatMap { Int($0) } ?? 0)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 else { return nil }
        for (n, part) in parts.enumerated() {
            if n > 0, pause > 0 { Thread.sleep(forTimeInterval: pause) }
            _ = part.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        }
        var response = Data(), chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            response.append(contentsOf: chunk[0..<n])
        }
        return response
    }
    private static func request(_ target: String, _ operation: String, token: String, body: String) -> Data {
        Data("POST /\(target)/\(operation) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
    }
    private static func json(_ response: Data?) -> Object? {
        guard let response, let split = response.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        return try? JSONSerialization.jsonObject(with: response[split.upperBound...]) as? Object
    }
    private func off<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in Thread { continuation.resume(returning: work()) }.start() }
    }
    @MainActor private func transport(_ answer: @escaping (String, String, Object) async throws -> Object) async throws -> TerminalCLITransport {
        let t = try TerminalCLITransport()
        t.onRequest = answer
        try await t.start()
        addTeardownBlock { @MainActor in t.stop() }
        return t
    }
    @MainActor private func settled(_ t: TerminalCLITransport) async {
        for _ in 0..<100 where t.connections.count > 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @MainActor func testAWholeRequestIsAnsweredAsJSONOnTheMainActorAndTheConnectionCloses() async throws {
        var calls: [(String, String, Bool)] = []
        let t = try await transport { target, operation, body in
            calls.append((target, operation, Thread.isMainThread))
            return ["target": target, "operation": operation, "n": body["n"] as? Int ?? -1]
        }
        let endpoint = t.endpoint, token = t.token
        let response = await off { Self.exchange(endpoint, [Self.request("session-1", "poll", token: token, body: "{\"n\":7}")]) }
        let text = String(decoding: response ?? Data(), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK\r\n"), text)
        XCTAssertTrue(text.contains("Connection: close\r\n"), text)
        XCTAssertEqual(Self.json(response)?["target"] as? String, "session-1")
        XCTAssertEqual(Self.json(response)?["operation"] as? String, "poll")
        XCTAssertEqual(Self.json(response)?["n"] as? Int, 7)
        XCTAssertEqual(calls.count, 1); XCTAssertEqual(calls.first?.2, true, "the answer runs on the main actor")
        await settled(t)
        XCTAssertEqual(t.connections.count, 0)
    }

    @MainActor func testARequestThatArrivesInPiecesIsAnsweredOnceWhole() async throws {
        var calls = 0
        let t = try await transport { _, _, body in calls += 1; return ["text": body["text"] as? String ?? ""] }
        let endpoint = t.endpoint, whole = Self.request("s", "prompt", token: t.token, body: "{\"text\":\"" + String(repeating: "é", count: 40_000) + "\"}")
        let parts = [whole.prefix(30), whole.dropFirst(30).prefix(50_000), whole.dropFirst(50_030)].map { Data($0) }
        let response = await off { Self.exchange(endpoint, parts, pause: 0.05) }
        XCTAssertEqual((Self.json(response)?["text"] as? String)?.count, 40_000)
        XCTAssertEqual(calls, 1)
    }

    @MainActor func testAWrongTokenOrAMalformedRequestIsClosedUnanswered() async throws {
        var calls = 0
        let t = try await transport { _, _, _ in calls += 1; return [:] }
        let endpoint = t.endpoint, token = t.token
        for request in [Self.request("s", "poll", token: "wrong", body: "{}"),
                        Data("GET /s/poll HTTP/1.1\r\nAuthorization: Bearer \(token)\r\nContent-Length: 2\r\n\r\n{}".utf8),
                        Self.request("s/x", "poll", token: token, body: "{}"),
                        Self.request("s", "poll", token: token, body: "[1]")] {
            let response = await off { Self.exchange(endpoint, [request]) }
            XCTAssertEqual(response, Data(), String(decoding: request, as: UTF8.self))
        }
        XCTAssertEqual(calls, 0)
        await settled(t)
        XCTAssertEqual(t.connections.count, 0)
    }

    @MainActor func testAnErrorIsAnsweredAsAnErrorObject() async throws {
        let t = try await transport { _, _, _ in throw YmuxError.message("This terminal CLI connection is no longer active") }
        let endpoint = t.endpoint, token = t.token
        let response = await off { Self.exchange(endpoint, [Self.request("s", "poll", token: token, body: "{}")]) }
        XCTAssertEqual(Self.json(response)?["error"] as? String, "This terminal CLI connection is no longer active")
    }

    /// While the main thread is busy, connections are still accepted and their requests read and
    /// parsed; only the answer waits for the main actor.
    @MainActor func testRequestsAreReadWhileTheMainThreadIsBusy() async throws {
        var answeredAt: TimeInterval = 0
        let t = try await transport { _, _, _ in answeredAt = ProcessInfo.processInfo.systemUptime; return ["ok": true] }
        let endpoint = t.endpoint, token = t.token, connections = t.connections
        final class Seen: @unchecked Sendable { var readAt: TimeInterval = 0; var response: Data? }
        let seen = Seen(), sent = DispatchSemaphore(value: 0)
        Thread {
            Thread.sleep(forTimeInterval: 0.05)
            let request = Thread { seen.response = Self.exchange(endpoint, [Self.request("s", "poll", token: token, body: "{}")]); sent.signal() }
            request.start()
            for _ in 0..<200 where connections.requestsRead == 0 { Thread.sleep(forTimeInterval: 0.005) }
            if connections.requestsRead == 1 { seen.readAt = ProcessInfo.processInfo.systemUptime }
        }.start()
        // The main thread is busy for half a second.
        let busyUntil = ProcessInfo.processInfo.systemUptime + 0.5
        while ProcessInfo.processInfo.systemUptime < busyUntil {}
        _ = await off { sent.wait(timeout: .now() + 5) }
        XCTAssertGreaterThan(seen.readAt, 0, "read while the main thread was busy")
        XCTAssertLessThan(seen.readAt, busyUntil)
        XCTAssertGreaterThanOrEqual(answeredAt, busyUntil, "answered on the main actor, once it was free")
        XCTAssertEqual(Self.json(seen.response)?["ok"] as? Bool, true)
    }

    @MainActor func testManyConnectionsAtOnceAreAllAnswered() async throws {
        let t = try await transport { target, _, _ in ["target": target] }
        let endpoint = t.endpoint, token = t.token
        let answers = await withTaskGroup(of: String?.self) { group in
            for n in 0..<100 {
                group.addTask { await self.off { Self.json(Self.exchange(endpoint, [Self.request("s\(n)", "poll", token: token, body: "{}")]))?["target"] as? String } }
            }
            var all: [String?] = []
            for await answer in group { all.append(answer) }
            return all
        }
        XCTAssertEqual(Set(answers.compactMap { $0 }), Set((0..<100).map { "s\($0)" }))
        await settled(t)
        XCTAssertEqual(t.connections.count, 0)
    }

    /// A connection that never sends a whole request is closed after its lifetime; one over the
    /// limit is closed at once.
    @MainActor func testIdleConnectionsCloseAfterTheirLifetimeAndTheLimitHolds() async throws {
        let t = try TerminalCLITransport()
        t.connections.lifetime = 0.3; t.connections.maxConnections = 2
        try await t.start()
        defer { t.stop() }
        let endpoint = t.endpoint
        let started = ProcessInfo.processInfo.systemUptime
        let results = await withTaskGroup(of: (Data?, TimeInterval).self) { group in
            for n in 0..<3 {
                group.addTask {
                    await self.off {
                        Thread.sleep(forTimeInterval: Double(n) * 0.05)
                        let response = Self.exchange(endpoint, [Data("POST /s/poll HTTP/1.1\r\n".utf8)])
                        return (response, ProcessInfo.processInfo.systemUptime - started)
                    }
                }
            }
            var all: [(Data?, TimeInterval)] = []
            for await result in group { all.append(result) }
            return all.sorted { $0.1 < $1.1 }
        }
        XCTAssertEqual(results.map(\.0), [Data(), Data(), Data()], "none is answered")
        XCTAssertLessThan(results[0].1, 0.25, "the third is closed at once")
        XCTAssertGreaterThanOrEqual(results[1].1, 0.3); XCTAssertLessThan(results[2].1, 2)
        XCTAssertEqual(t.connections.count, 0)
    }
}
#endif
