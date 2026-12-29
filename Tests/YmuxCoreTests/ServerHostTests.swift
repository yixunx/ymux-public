import XCTest
import YmuxProtocol
@testable import YmuxCore

/// The server host's parts (`ymuxd`, docs/ymuxd.md): Claude's loopback HTTP transport on
/// POSIX sockets, folder trust, the node preamble, the host socket and its stdio bridge.
/// They run on macOS and Linux.
final class ServerHostTests: XCTestCase {

    // MARK: Claude's transport

    private func request(_ path: String, token: String, body: String, extra: String = "") -> Data {
        Data("POST \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\(extra)\r\n\(body)".utf8)
    }

    func testParseAcceptsOnlyAWholeAuthorizedPostWithAJSONObject() {
        let token = "secret"
        let whole = request("/session/ack", token: token, body: #"{"id":"1"}"#)
        XCTAssertEqual(ClaudeTransport.parse(whole, token: token), .request("session", "ack", ["id": "1"]))
        XCTAssertEqual(ClaudeTransport.parse(whole.prefix(20), token: token), .incomplete, "Headers not finished")
        XCTAssertEqual(ClaudeTransport.parse(whole.dropLast(3), token: token), .incomplete, "Body not finished")
        XCTAssertEqual(ClaudeTransport.parse(request("/session/ack", token: "other", body: "{}"), token: token), .invalid, "Wrong token")
        XCTAssertEqual(ClaudeTransport.parse(Data("GET /session/ack HTTP/1.1\r\nAuthorization: Bearer secret\r\nContent-Length: 0\r\n\r\n".utf8), token: token), .invalid, "Not a POST")
        XCTAssertEqual(ClaudeTransport.parse(request("/session/ack", token: token, body: "{}", extra: "Transfer-Encoding: chunked\r\n"), token: token), .invalid, "Chunked")
        XCTAssertEqual(ClaudeTransport.parse(request("/a/b/c", token: token, body: "{}"), token: token), .invalid, "Route isn't target/operation")
        XCTAssertEqual(ClaudeTransport.parse(request("/a/b", token: token, body: "[1]"), token: token), .invalid, "Body isn't an object")
        XCTAssertEqual(ClaudeTransport.parse(Data(count: 4_194_305), token: token), .invalid, "Over 4 MB")
        let response = String(decoding: ClaudeTransport.response(["ok": true]) ?? Data(), as: UTF8.self)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK\r\n") && response.contains("Connection: close\r\n") && response.hasSuffix("\r\n\r\n{\"ok\":true}"), response)
    }

    /// Sends `chunks` to 127.0.0.1:`port`, pausing between them, and returns everything
    /// read until the server closes (or 5 seconds pass).
    nonisolated private static func exchange(port: UInt16, _ chunks: [Data], pause: TimeInterval = 0.1) -> Data {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { _ = close(fd) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET); address.sin_port = port.bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard connected == 0 else { return Data("connect failed".utf8) }
        for (i, chunk) in chunks.enumerated() {
            if i > 0 { usleep(useconds_t(pause * 1_000_000)) }
            _ = chunk.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        }
        var received = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            received.append(contentsOf: buffer[0..<n])
        }
        return received
    }
    private func exchange(port: UInt16, _ chunks: [Data]) async -> String {
        String(decoding: await Task.detached { Self.exchange(port: port, chunks) }.value, as: UTF8.self)
    }

    /// The scenario each listener must pass: answered once and closed; a request in
    /// pieces; nothing for a wrong token or an oversized body; an error as JSON.
    @MainActor private func checkListener(port: UInt16, token: String, file: StaticString = #filePath, line: UInt = #line) async {
        let answer = await exchange(port: port, [request("/s1/echo", token: token, body: #"{"text":"hi 你好"}"#)])
        XCTAssertTrue(answer.hasPrefix("HTTP/1.1 200 OK"), answer, file: file, line: line)
        XCTAssertTrue(answer.contains("Connection: close"), answer, file: file, line: line)
        XCTAssertTrue(answer.hasSuffix(#"{"echo":"s1 echo hi 你好"}"#), answer, file: file, line: line)
        let whole = request("/s2/echo", token: token, body: #"{"text":"split"}"#)
        let pieces = await exchange(port: port, [whole.prefix(30), whole.dropFirst(30).dropLast(4), whole.suffix(4)])
        XCTAssertTrue(pieces.hasSuffix(#"{"echo":"s2 echo split"}"#), pieces, file: file, line: line)
        let refused = await exchange(port: port, [request("/s1/echo", token: "wrong", body: "{}")])
        XCTAssertEqual(refused, "", "A wrong token gets no answer", file: file, line: line)
        let failed = await exchange(port: port, [request("/s1/fail", token: token, body: "{}")])
        XCTAssertTrue(failed.hasSuffix(#"{"error":"failed on purpose"}"#), failed, file: file, line: line)
        let huge = await exchange(port: port, [Data("POST /s1/echo HTTP/1.1\r\nAuthorization: Bearer \(token)\r\nContent-Length: 5000000\r\n\r\n".utf8)])
        XCTAssertEqual(huge, "", "A body over the limit gets no answer", file: file, line: line)
        // Several at once.
        let answers = await withTaskGroup(of: String.self) { group in
            for i in 0..<8 { group.addTask { await self.exchange(port: port, [self.request("/c\(i)/echo", token: token, body: #"{"text":"x"}"#)]) } }
            return await group.reduce(into: [String]()) { $0.append($1) }
        }
        for i in 0..<8 { XCTAssertEqual(answers.filter { $0.hasPrefix("HTTP/1.1 200 OK") && $0.hasSuffix(#"{"echo":"c\#(i) echo x"}"#) }.count, 1, "c\(i)", file: file, line: line) }
    }
    @MainActor private func echo(_ target: String, _ operation: String, _ body: Object) async throws -> Object {
        if operation == "fail" { throw YmuxError.message("failed on purpose") }
        return ["echo": "\(target) \(operation) \(body["text"] as? String ?? "")"]
    }

    /// The platform's listener: Network.framework on macOS, LoopbackHTTPServer on Linux.
    @MainActor func testClaudeTransportAnswersOneRequestPerConnection() async throws {
        let transport = try ClaudeTransport()
        transport.onRequest = { [unowned self] in try await self.echo($0, $1, $2) }
        try await transport.start(); defer { transport.stop() }
        let port = try XCTUnwrap(UInt16(transport.endpoint.split(separator: ":").last ?? ""))
        XCTAssertTrue(transport.endpoint.hasPrefix("http://127.0.0.1:"))
        await checkListener(port: port, token: transport.token)
    }

    /// Linux's listener, on macOS too, against the same scenario.
    @MainActor func testPOSIXListenerBehavesAsTheTransport() async throws {
        let server = try LoopbackHTTPServer()
        let token = "posix-token"
        server.parse = { ClaudeTransport.parse($0, token: token) }
        server.handle = { [unowned self] target, operation, body in
            do { return .json(UncheckedObject(try await self.echo(target, operation, body))) }
            catch { return .json(UncheckedObject(["error": error.localizedDescription])) }
        }
        server.start(); defer { server.stop() }
        await checkListener(port: server.port, token: token)
        // A connection that never finishes its request is closed after the lifetime.
        let quick = try LoopbackHTTPServer()
        quick.parse = { ClaudeTransport.parse($0, token: token) }
        quick.connectionLifetime = 0.5
        quick.start(); defer { quick.stop() }
        let started = Date()
        let partial = await exchange(port: quick.port, [Data("POST /a/b HTTP/1.1\r\n".utf8)])
        XCTAssertEqual(partial, "")
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "Closed by the server's lifetime, not the client's timeout")
    }

    // MARK: Folder trust

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }
    /// The real files, to check no test touches them.
    private func realTrustFiles() -> [String: Data?] {
        let home = NSHomeDirectory()
        return [home + "/.claude.json": FileManager.default.contents(atPath: home + "/.claude.json"),
                home + "/.codex/config.toml": FileManager.default.contents(atPath: home + "/.codex/config.toml")]
    }

    func testClaudeTrustKeepsTheRestOfTheFileAndWritesOnlyWhenNeeded() throws {
        let real = realTrustFiles()
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".claude.json")
        try FolderTrust.trustForClaude("/srv/p1", home: home)
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
        XCTAssertEqual((root["projects"] as? Object)?["/srv/p1"] as? Object as NSDictionary?, ["hasTrustDialogAccepted": true])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        try JSONSerialization.data(withJSONObject: ["numStartups": 7, "oauthAccount": ["email": "x"],
            "projects": ["/srv/p2": ["allowedTools": ["Bash"], "hasTrustDialogAccepted": false], "/other": ["history": [1]]]]).write(to: file)
        try FolderTrust.trustForClaude("/srv/p2", home: home)
        root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
        XCTAssertEqual(root["numStartups"] as? Int, 7)
        XCTAssertNotNil(root["oauthAccount"])
        let projects = try XCTUnwrap(root["projects"] as? Object)
        XCTAssertEqual((projects["/srv/p2"] as? Object)?["hasTrustDialogAccepted"] as? Bool, true)
        XCTAssertEqual((projects["/srv/p2"] as? Object)?["allowedTools"] as? [String], ["Bash"], "The entry's other keys stay")
        XCTAssertNotNil(projects["/other"], "Other folders stay")

        let before = try Data(contentsOf: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        try FolderTrust.trustForClaude("/srv/p2", home: home)
        XCTAssertEqual(try Data(contentsOf: file), before)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, Date(timeIntervalSince1970: 1_000_000), "Already trusted: no write")

        try Data("{ not json".utf8).write(to: file)
        XCTAssertThrowsError(try FolderTrust.trustForClaude("/srv/p3", home: home), "An unreadable file isn't replaced")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{ not json")
        XCTAssertEqual(realTrustFiles(), real, "The real ~/.claude.json and ~/.codex/config.toml are untouched")
    }

    func testCodexTrustEditsOnlyItsProjectTable() throws {
        let real = realTrustFiles()
        let home = try temporaryHome(); defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".codex/config.toml")
        try FolderTrust.trustForCodex("/srv/p1", home: home, codexHome: nil)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "[projects.\"/srv/p1\"]\ntrust_level = \"trusted\"\n")

        let existing = """
        model = "gpt-6"

        [projects."/srv/p2"]
        trust_level = "untrusted"
        notes = "kept"

        [projects."/srv/p3"]
        other = 1

        [mcp_servers.x]
        command = "y"
        """
        try existing.write(to: file, atomically: true, encoding: .utf8)
        try FolderTrust.trustForCodex("/srv/p2", home: home, codexHome: nil)
        try FolderTrust.trustForCodex("/srv/p3", home: home, codexHome: nil)
        try FolderTrust.trustForCodex(#"/srv/with "quote""#, home: home, codexHome: nil)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(text, """
        model = "gpt-6"

        [projects."/srv/p2"]
        trust_level = "trusted"
        notes = "kept"

        [projects."/srv/p3"]
        trust_level = "trusted"
        other = 1

        [mcp_servers.x]
        command = "y"

        [projects."/srv/with \\"quote\\""]
        trust_level = "trusted"

        """)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        try FolderTrust.trustForCodex("/srv/p3", home: home, codexHome: nil)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, Date(timeIntervalSince1970: 1_000_000), "Already trusted: no write")

        let codexHome = home.appendingPathComponent("elsewhere")
        try FolderTrust.trustForCodex("/srv/p4", home: home, codexHome: codexHome.path)
        XCTAssertTrue(try String(contentsOf: codexHome.appendingPathComponent("config.toml"), encoding: .utf8).contains(#"[projects."/srv/p4"]"#), "CODEX_HOME wins")
        XCTAssertEqual(realTrustFiles(), real, "The real ~/.claude.json and ~/.codex/config.toml are untouched")
    }

    func testManagedFoldersAreUnderTheRoot() throws {
        let root = try temporaryHome(); defer { try? FileManager.default.removeItem(at: root) }
        let inside = root.appendingPathComponent("projects/p1")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
        let projects = root.appendingPathComponent("projects").path
        XCTAssertTrue(FolderTrust.isManaged(inside.path, root: projects))
        XCTAssertTrue(FolderTrust.isManaged(projects, root: projects))
        XCTAssertTrue(FolderTrust.isManaged(link.path, root: projects), "Resolved through links")
        XCTAssertFalse(FolderTrust.isManaged(projects + "-other/p", root: projects), "A sibling with the same prefix isn't inside")
        XCTAssertFalse(FolderTrust.isManaged("/", root: projects))
        XCTAssertFalse(FolderTrust.isManaged(inside.path, root: ""))
    }

    /// Only a server host trusts folders, only ymux's (under the projects folder or a
    /// project's registered workspace), and only in its own home.
    @MainActor func testCoordinatorTrustsOnlyManagedFoldersWhenItsAServer() throws {
        let real = realTrustFiles()
        let dir = try temporaryHome(); defer { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("home"), projects = dir.appendingPathComponent("projects"), code = dir.appendingPathComponent("code")
        for folder in [home, projects.appendingPathComponent("p1"), code, dir.appendingPathComponent("elsewhere")] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path
        c.state.workspaceBindings = [projects.appendingPathComponent("p1").path: [code.path]]
        c.trustHome = home
        let claude = Session(projectID: projects.appendingPathComponent("p1").path, title: "lead", workspace: projects.appendingPathComponent("p1").path)
        var codex = Session(projectID: claude.projectID, title: "worker", workspace: code.path)
        codex.modelChoice = ModelChoice(provider: .codex, model: "m", effort: "low")
        var outside = claude; outside.workspace = dir.appendingPathComponent("elsewhere").path
        var claudeSession = claude; claudeSession.modelChoice = ModelChoice(provider: .claude, model: "haiku", effort: "low")

        XCTAssertFalse(c.trustsManagedFolders, "The Mac app never trusts folders")
        c.trustManagedFolder(claudeSession)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude.json").path))

        c.trustsManagedFolders = true
        c.trustManagedFolder(claudeSession); c.trustManagedFolder(codex); c.trustManagedFolder(outside)
        let claudeFile = try String(contentsOf: home.appendingPathComponent(".claude.json"), encoding: .utf8)
        let resolvedProject = FolderTrust.canonical(projects.appendingPathComponent("p1").path)
        XCTAssertFalse(claudeFile.contains("\\/"), "Slashes as Claude writes them")
        XCTAssertTrue(claudeFile.contains(resolvedProject), claudeFile)
        XCTAssertFalse(claudeFile.contains("elsewhere"), "A folder ymux doesn't manage isn't trusted")
        let codexFile = try String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8)
        XCTAssertTrue(codexFile.contains(FolderTrust.canonical(code.path)), "A registered workspace is managed")
        #if canImport(Darwin)
        XCTAssertTrue(resolvedProject.hasPrefix("/private/"), "The real path, as getcwd reports it")
        #endif
        XCTAssertEqual(realTrustFiles(), real, "The real ~/.claude.json and ~/.codex/config.toml are untouched")
    }

    // MARK: Node preamble

    @MainActor func testServerPreambleFollowsEveryAgentsInstructions() {
        defer { Coordinator.nodePreamble = "" }
        let manager = Session(projectID: "/p", title: "manager", workspace: "/p", manager: true)
        var worker = Session(projectID: "/p", title: "worker", workspace: "/p"); worker.parentID = manager.id
        var standalone = worker; standalone.standalone = true
        let mac = Coordinator.instructions(for: manager)
        XCTAssertFalse(mac.contains("ymux_node"), "Nothing on the Mac")

        Coordinator.nodePreamble = ServerNode.preamble(hostName: "ws", projectsFolder: "/home/coder/.local/share/ymux/projects")
        for session in [manager, worker] {
            let text = Coordinator.instructions(for: session)
            XCTAssertTrue(text.hasSuffix(Coordinator.nodePreamble), "After the instructions")
            XCTAssertTrue(text.contains(#"Linux server "ws""#))
        }
        XCTAssertEqual(Coordinator.instructions(for: standalone), "", "A standalone chat still has none")
        let preamble = Coordinator.nodePreamble
        for phrase in ["not on the owner's Mac", "/Users/...", "$OBSIDIAN_ROOT", "/home/coder/.local/share/ymux/projects", "own copy", "goal discussion", "completion evidence"] {
            XCTAssertTrue(preamble.contains(phrase), phrase)
        }
    }

    // MARK: Host socket and bridge

    private func shortDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/ymux-hs-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// `ymuxd connect`'s path: stdin and stdout bridged to the socket, the host API on the
    /// other end; closing stdin ends the connection and the bridge.
    @MainActor func testBridgeCarriesTheHostAPIAndEndsWithStdin() async throws {
        let dir = try shortDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("ymuxd.sock").path
        try "stale".write(toFile: path, atomically: true, encoding: .utf8)
        let socket = try HostSocket(path: path)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
        let c = try Coordinator(directory: dir.appendingPathComponent("data"))
        let service = HostService(model: c, hostName: "test-server", ymuxVersion: "test")
        let served = Lines()
        socket.start { fd, _ in
            let connection = StreamHostConnection(input: fd, output: fd)
            Task { @MainActor in
                await service.serve(connection, caller: .human(via: "ymuxd", identity: "test")).value
                served.append("ended"); connection.close()
            }
        }
        defer { socket.stop() }

        // The bridge's ends: what ssh would give `ymuxd connect` as stdin and stdout.
        var stdin: [Int32] = [0, 0], stdout: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&stdin), 0); XCTAssertEqual(pipe(&stdout), 0)
        let fd = try HostSocket.dial(path)
        let bridged = Lines()
        let (input, output) = (stdin[0], stdout[1])
        Thread.detachNewThread { HostSocket.bridge(socket: fd, input: input, output: output); bridged.append("returned") }
        let client = StreamHostConnection(input: stdout[0], output: stdin[1])
        let hostClient = HostClient()
        try await hostClient.connect(client, client: "test")
        let hello = await hostClient.snapshot().hello
        XCTAssertEqual(hello?.hostName, "test-server")

        // Closing stdin: the server sees the end, closes, and the bridge returns.
        _ = close(stdin[1])
        let deadline = Date().addingTimeInterval(5)
        while bridged.values.isEmpty || served.values.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(served.values, ["ended"], "The host saw the client go")
        XCTAssertEqual(bridged.values, ["returned"], "The bridge ended")
        for end in [stdin[0], stdout[0], stdout[1]] { _ = close(end) }

        socket.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "Stopping removes the socket file")
        XCTAssertThrowsError(try HostSocket.dial(path)) { XCTAssertTrue($0.localizedDescription.contains("isn't running"), $0.localizedDescription) }
    }

    func testStreamConnectionSplitsLinesAndEndsOnClose() async throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let a = StreamHostConnection(input: fds[0], output: fds[0]), b = StreamHostConnection(input: fds[1], output: fds[1])
        let long = String(repeating: "x", count: 300_000)
        a.send("one"); a.send("two 二"); a.send(long)
        let first = await b.receive(), second = await b.receive(), third = await b.receive()
        XCTAssertEqual(first, "one"); XCTAssertEqual(second, "two 二"); XCTAssertEqual(third?.count, long.count)
        a.close()
        let end = await b.receive()
        XCTAssertNil(end, "The other end closing ends receive")
        b.send("after the other end left")  // must not raise SIGPIPE
        b.close()
    }

    /// A process `connect` and `ensure-running` start outlives them: a session of its own,
    /// output to its log, stdin from /dev/null.
    func testDetachedProcessHasItsOwnSessionAndLog() throws {
        let dir = try shortDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("out.log").path
        let pid = try ServerNode.spawnDetached("/bin/sh", arguments: ["-c", "echo started; read line; echo \"stdin:$line:\"; echo oops >&2; sleep 1"], log: log)
        XCTAssertEqual(getsid(pid), pid, "A session leader")
        var status: Int32 = 0
        XCTAssertEqual(waitpid(pid, &status, 0), pid)
        XCTAssertEqual(try String(contentsOfFile: log, encoding: .utf8), "started\nstdin::\noops\n")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: log)[.posixPermissions] as? Int, 0o600)
    }
}

/// Lines collected from other threads.
final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var values: [String] { lock.withLock { stored } }
    func append(_ line: String) { lock.withLock { stored.append(line) } }
}
