import Foundation
#if canImport(Network)
import Network
#endif

/// One authenticated loopback endpoint for the app's terminal-hosted agent CLIs.
/// Acknowledgements are per command; a lost response never retries a prompt.
@MainActor final class TerminalCLITransport {
    let token = UUID().uuidString + UUID().uuidString
    var onRequest: ((String, String, Object) async throws -> Object?)?
    #if canImport(Network)
    private let listener: NWListener
    /// Its connections, on a queue of their own: each agent's plugin polls several times a second,
    /// each time on a new connection, and accepting, reading, parsing and answering them on the
    /// main thread delayed typing (#485). Only the answer itself runs on the main actor.
    nonisolated let connections: TerminalCLIConnections
    var endpoint: String { "http://127.0.0.1:\(listener.port!.rawValue)" }
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        connections = TerminalCLIConnections(token: token)
        connections.handle = { [weak self] target, operation, body, reply in
            Task { @MainActor in
                guard let self else { reply(.close); return }
                let result = await self.answer(target, operation, body.value)
                reply(result.map { .json(UncheckedObject($0)) } ?? .accepted)
            }
        }
        listener.newConnectionHandler = { [connections] c in connections.accept(c) }
    }
    func start() async throws {
        let queue = connections.queue
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // Runs on `queue` only, one call at a time.
            final class Once: @unchecked Sendable { var waiting = true }
            let once = Once()
            listener.stateUpdateHandler = { state in
                guard once.waiting else { return }
                switch state {
                case .ready: once.waiting = false; continuation.resume()
                case .failed(let error): once.waiting = false; continuation.resume(throwing: error)
                case .cancelled: once.waiting = false; continuation.resume(throwing: YmuxError.message("Claude connection cancelled"))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        connections.startSweeping()
    }
    func stop() { listener.cancel(); connections.stop() }
    #else
    // Linux (ymuxd): the same listener on POSIX sockets.
    private let server: LoopbackHTTPServer
    var endpoint: String { "http://127.0.0.1:\(server.port)" }
    init() throws {
        server = try LoopbackHTTPServer()
        let token = token
        server.parse = { Self.parse($0, token: token) }
        server.handle = { [weak self] target, operation, body in
            guard let self else { return .close }
            let result = await self.answer(target, operation, body)
            return result.map { .json(UncheckedObject($0)) } ?? .accepted
        }
    }
    func start() async throws { server.start() }
    func stop() { server.stop() }
    #endif

    /// What a connection's bytes so far are: a whole request, not yet one, or not one at all.
    enum Parsed: Equatable {
        case incomplete, invalid
        case request(String, String, Object)
        static func == (a: Parsed, b: Parsed) -> Bool {
            switch (a, b) {
            case (.incomplete, .incomplete), (.invalid, .invalid): return true
            case (.request(let t1, let o1, let b1), .request(let t2, let o2, let b2)): return t1 == t2 && o1 == o2 && jsonText(b1) == jsonText(b2)
            default: return false
            }
        }
    }
    /// One request: `POST /<target>/<operation>` with the bearer token and a JSON object
    /// body of at most 4 MB, no chunked encoding.
    nonisolated static func parse(_ bytes: Data, token: String) -> Parsed {
        guard bytes.count <= 4_194_304 else { return .invalid }
        guard let split = bytes.range(of: Data("\r\n\r\n".utf8)), let header = String(data: bytes[..<split.lowerBound], encoding: .utf8) else { return .incomplete }
        let lines = header.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() { if let colon = line.firstIndex(of: ":") { headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) } }
        guard headers["authorization"] == "Bearer " + token, parts.count == 3, parts[0] == "POST", headers["transfer-encoding"] == nil,
              let count = Int(headers["content-length"] ?? ""), count >= 0, count <= 4_000_000 else { return .invalid }
        guard bytes.count >= split.upperBound + count else { return .incomplete }
        let route = parts[1].split(separator: "/").map(String.init)
        guard route.count == 2, let body = try? JSONSerialization.jsonObject(with: bytes[split.upperBound..<(split.upperBound + count)]) as? Object else { return .invalid }
        return .request(route[0], route[1], body)
    }
    /// The per-session Streamable HTTP MCP URL served for Antigravity ACP (`POST /agy-mcp/<sessionID>`).
    func agyMCPEndpoint(for sessionID: String) -> String { endpoint + "/agy-mcp/" + sessionID }

    /// The answer to one request: JSON (200 OK).
    nonisolated static func response(_ value: Object) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        var data = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8); data.append(body)
        return data
    }
    /// The answer to one request: JSON (200 OK), 202 Accepted (MCP notification), or nil to close.
    nonisolated static func response(_ reply: TransportReply) -> Data? {
        switch reply {
        case .json(let boxed): return response(boxed.value)
        case .accepted: return Data("HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        case .close: return nil
        }
    }
    /// The request's answer, `nil` for 202 Accepted (JSON-RPC notification), or `{"error": …}`.
    private func answer(_ target: String, _ operation: String, _ body: Object) async -> Object? {
        do { return try await onRequest?(target, operation, body) }
        catch { return ["error": error.localizedDescription] }
    }
    func installPlugin(session: Session, directory: URL) throws -> URL {
        let root = directory.appendingPathComponent("claude/\(session.id)/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("hooks"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try "{\"name\":\"ymux\",\"version\":\"1.0.0\",\"description\":\"ymux session connection\",\"author\":{\"name\":\"ymux\"}}".write(to: root.appendingPathComponent(".claude-plugin/plugin.json"), atomically: true, encoding: .utf8)
        try "{\"modules\":[\"./register.js\"]}".write(to: root.appendingPathComponent("hooks/hooks.json"), atomically: true, encoding: .utf8)
        // The plugin saves each turn's end here until ymux has recorded it (ClaudeTurnEnds.swift).
        let turnEnds = directory.appendingPathComponent("claude/\(session.id)/turn-ends")
        try FileManager.default.createDirectory(at: turnEnds, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: turnEnds.path)
        let config: Object = ["url": endpoint + "/" + session.id, "binding": root.lastPathComponent, "token": token, "snapshot": directory.appendingPathComponent("claude/\(session.id)/transcript.json").path, "turnEnds": turnEnds.path]
        try ("const connection = " + jsonText(config) + ";\n" + Self.plugin).write(to: root.appendingPathComponent("hooks/register.js"), atomically: true, encoding: .utf8)
        return root
    }
}

/// How a `TerminalCLITransport` request should be answered on the wire.
enum TransportReply: Sendable {
    case json(UncheckedObject)
    case accepted
    case close
}

/// A JSON object that crosses between background I/O queues and the main actor; neither
/// side mutates it after handoff.
struct UncheckedObject: @unchecked Sendable {
    let value: Object
    init(_ value: Object) { self.value = value }
}

#if canImport(Network)
/// `TerminalCLITransport`'s open connections (#485). Everything here runs on `queue`: accepting
/// a connection, reading its request, parsing it, and sending the answer. `handle` gets each
/// whole request and calls its reply once with the answer, or nil to close without one.
final class TerminalCLIConnections: @unchecked Sendable {
    let queue = DispatchQueue(label: "ymux.terminal-cli.connections", qos: .userInitiated)
    let token: String
    var maxConnections = 128
    /// A connection still open this long after it was accepted is closed.
    var lifetime: TimeInterval = 30
    var handle: (@Sendable (String, String, UncheckedObject, @escaping @Sendable (TransportReply) -> Void) -> Void)?
    private var open: [UUID: (connection: NWConnection, accepted: TimeInterval)] = [:]
    private var buffers: [UUID: Data] = [:]
    private var sweeper: DispatchSourceTimer?

    init(token: String) { self.token = token }

    /// How many connections are open, and how many whole requests were read, for tests.
    var count: Int { queue.sync { open.count } }
    var requestsRead: Int { queue.sync { read } }
    private var read = 0

    func accept(_ c: NWConnection) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard open.count < maxConnections else { c.cancel(); return }
        let id = UUID()
        open[id] = (c, ProcessInfo.processInfo.systemUptime)
        c.start(queue: queue)
        receive(id)
    }
    /// Closes connections older than `lifetime`, checking a few times within it; one timer for
    /// all of them rather than one per connection.
    func startSweeping() {
        queue.async { [self] in
            guard sweeper == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let every = max(0.05, lifetime / 6)
            timer.schedule(deadline: .now() + every, repeating: every, leeway: .milliseconds(Int(every * 100)))
            timer.setEventHandler { [weak self] in self?.sweep() }
            sweeper = timer
            timer.resume()
        }
    }
    private func sweep() {
        let now = ProcessInfo.processInfo.systemUptime
        for (id, entry) in open where now - entry.accepted >= lifetime { remove(id) }
    }
    func stop() {
        queue.sync {
            sweeper?.cancel(); sweeper = nil
            for entry in open.values { entry.connection.cancel() }
            open.removeAll(); buffers.removeAll()
        }
    }
    private func remove(_ id: UUID) { open.removeValue(forKey: id)?.connection.cancel(); buffers[id] = nil }
    private func receive(_ id: UUID) {
        open[id]?.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, self.open[id] != nil else { return }
            if let data { self.buffers[id, default: Data()].append(data) }
            switch TerminalCLITransport.parse(self.buffers[id] ?? Data(), token: self.token) {
            case .invalid: self.remove(id); return
            case .request(let target, let operation, let body):
                self.buffers[id] = nil; self.read += 1
                guard let handle = self.handle else { self.remove(id); return }
                handle(target, operation, UncheckedObject(body)) { [weak self] answer in
                    guard let self else { return }
                    self.queue.async { self.respond(answer, id: id) }
                }
                return
            case .incomplete: break
            }
            if done || error != nil { self.remove(id) } else { self.receive(id) }
        }
    }
    private func respond(_ reply: TransportReply, id: UUID) {
        guard let connection = open[id]?.connection, let data = TerminalCLITransport.response(reply) else { remove(id); return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.remove(id) }
        })
    }
}
#endif

// Keep the original internal name for the Claude regression tests and socket parser.
typealias ClaudeTransport = TerminalCLITransport
