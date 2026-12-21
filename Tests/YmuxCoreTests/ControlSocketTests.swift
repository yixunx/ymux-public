import XCTest
@testable import YmuxCore

/// #218: tools outside ymux (an Alfred workflow, a script) message the goal manager
/// through an owner-only Unix socket in the data directory.
final class ControlSocketTests: XCTestCase {
    /// Socket paths are limited to 103 bytes, so the tests use a short folder.
    private func shortDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: "/private/tmp/ymux-cs-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func request(_ object: Object, _ dir: URL) async throws -> Object {
        try await Task.detached { try ControlSocket.request(object, directory: dir, timeout: 10) }.value
    }

    func testRoundTripOwnerOnlyFileAndCleanup() async throws {
        let dir = try shortDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent(ControlSocket.fileName).path
        // A file left by a crashed run is replaced.
        try "stale".write(toFile: path, atomically: true, encoding: .utf8)
        let socket = try ControlSocket(directory: dir) { request in ["ok": true, "echo": request["text"] as? String ?? ""] }
        socket.start()
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let text = "hello 你好\n" + String(repeating: "x", count: 100_000)
        let reply = try await request(["command": "message-manager", "text": text], dir)
        XCTAssertEqual(reply["echo"] as? String, text, "Newlines and long text survive the one-line framing")
        // Several clients at once.
        let replies = try await withThrowingTaskGroup(of: String.self) { group in
            for i in 0..<5 { group.addTask { try await self.request(["text": "m\(i)"], dir)["echo"] as? String ?? "" } }
            return try await group.reduce(into: Set<String>()) { $0.insert($1) }
        }
        XCTAssertEqual(replies, Set((0..<5).map { "m\($0)" }))
        socket.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "Stopping removes the socket file")
        do { _ = try await request(["text": "x"], dir); XCTFail("No app is listening") }
        catch { XCTAssertTrue(error.localizedDescription.contains("isn't running"), error.localizedDescription) }
    }

    /// Its descriptor is closed once. By the time a stopped socket is released, the number may
    /// belong to something else.
    func testReleasingAStoppedSocketLeavesOthersDescriptorsOpen() async throws {
        let dir = try shortDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent(ControlSocket.fileName).path
        var socket: ControlSocket? = try ControlSocket(directory: dir) { _ in ["ok": true] }
        socket?.start(); socket?.stop()
        for _ in 0..<1000 where FileManager.default.fileExists(atPath: path) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "closed")
        // New descriptors take the lowest free numbers, so one of these gets the socket's.
        let others = (0..<32).map { _ in open("/dev/null", O_RDONLY) }
        defer { others.forEach { close($0) } }
        socket = nil
        XCTAssertEqual(others.filter { fcntl($0, F_GETFD) < 0 }, [])
    }

    func testMalformedRequestsAndLongPaths() async throws {
        let dir = try shortDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let socket = try ControlSocket(directory: dir) { _ in ["ok": true] }
        socket.start(); defer { socket.stop() }
        // Not JSON: the app answers with an error instead of dropping the connection.
        let raw = try await Task.detached { () -> String in
            let fd = socket_(dir)
            defer { close(fd) }
            _ = "not json\n".withCString { write(fd, $0, 9) }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let n = read(fd, &buffer, buffer.count)
            return String(decoding: buffer[0..<max(0, n)], as: UTF8.self)
        }.value
        XCTAssertTrue(raw.contains("isn't a JSON object"), raw)
        let long = URL(fileURLWithPath: "/private/tmp/" + String(repeating: "d", count: 120))
        XCTAssertThrowsError(try ControlSocket(directory: long) { _ in [:] }) { XCTAssertTrue($0.localizedDescription.contains("too long")) }
    }

    @MainActor func testMessagesReachTheGoalManagerAsTurnOrSteer() async throws {
        let dir = try shortDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        defer { c.client.disconnect() }
        // No goal manager yet.
        var reply = await c.handleControlRequest(["command": "message-manager", "text": "Plan my week"])
        XCTAssertEqual(reply["ok"] as? Bool, false)
        XCTAssertTrue(string(reply["error"]).contains("no goal manager"), string(reply["error"]))
        var manager = Session(projectID: "meta", title: "Goal manager", workspace: dir.path, manager: true); manager.threadID = "manager"
        c.state.sessions = [manager]
        let peer = try WebSocketFixture(); defer { withExtendedLifetime(peer) {} }
        try await c.client.connect(endpoint: peer.endpoint, token: "test")
        // Through the real socket: idle → a new turn with the text.
        let socket = try ControlSocket(directory: dir) { [weak c] request in await c?.handleControlRequest(request) ?? [:] }
        socket.start(); defer { socket.stop() }
        reply = try await request(["command": "message-manager", "text": "Plan my week"], dir)
        XCTAssertEqual(reply["ok"] as? Bool, true, string(reply["error"]))
        XCTAssertEqual(reply["result"] as? String, "sent")
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start"])
        XCTAssertEqual(c.state.sessions[0].intent, "Plan my week")
        // Working → steered into the running turn.
        c.state.sessions[0].activeTurn = "busy"; c.state.sessions[0].activity = "Running"
        reply = try await request(["command": "message-manager", "text": "Also book the dentist"], dir)
        XCTAssertEqual(reply["result"] as? String, "steered", string(reply["error"]))
        XCTAssertEqual(c.state.receipts.map(\.operation), ["turn/start", "turn/steer"])
        // Empty text and unknown commands are refused.
        reply = try await request(["command": "message-manager", "text": "  "], dir)
        XCTAssertEqual(reply["ok"] as? Bool, false)
        reply = try await request(["command": "delete-everything"], dir)
        XCTAssertTrue(string(reply["error"]).contains("Unknown command"))
        XCTAssertEqual(c.state.receipts.count, 2)
    }
}

/// A raw connection for sending bytes that aren't a valid request.
private func socket_(_ dir: URL) -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(dir.appendingPathComponent(ControlSocket.fileName).path.utf8)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes); $0[bytes.count] = 0 }
    _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    return fd
}
