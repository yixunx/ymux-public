import Foundation
#if canImport(Network)
import Network
#endif

/// One authenticated loopback endpoint for the app's terminal-hosted agent CLIs.
/// Acknowledgements are per command; a lost response never retries a prompt.
@MainActor final class TerminalCLITransport {
    let token = UUID().uuidString + UUID().uuidString
    var onRequest: ((String, String, Object) async throws -> Object)?
    #if canImport(Network)
    private let listener: NWListener
    private var connections: [UUID: NWConnection] = [:]
    private var buffers: [UUID: Data] = [:]
    var endpoint: String { "http://127.0.0.1:\(listener.port!.rawValue)" }
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c) } }
    }
    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var waiting = true
            listener.stateUpdateHandler = { state in Task { @MainActor in
                guard waiting else { return }
                switch state {
                case .ready: waiting = false; continuation.resume()
                case .failed(let error): waiting = false; continuation.resume(throwing: error)
                case .cancelled: waiting = false; continuation.resume(throwing: YmuxError.message("Claude connection cancelled"))
                default: break
                }
            } }
            listener.start(queue: .main)
        }
    }
    func stop() { listener.cancel(); for c in connections.values { c.cancel() }; connections.removeAll(); buffers.removeAll() }
    private func accept(_ c: NWConnection) {
        guard connections.count < 128 else { c.cancel(); return }
        let id = UUID(); connections[id] = c; c.start(queue: .main); receive(id)
        Task { try? await Task.sleep(nanoseconds: 30_000_000_000); self.remove(id) }
    }
    private func remove(_ id: UUID) { connections.removeValue(forKey: id)?.cancel(); buffers[id] = nil }
    private func receive(_ id: UUID) {
        connections[id]?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.connections[id] != nil else { return }
                if let data { self.buffers[id, default: Data()].append(data) }
                switch Self.parse(self.buffers[id] ?? Data(), token: self.token) {
                case .invalid: self.remove(id); return
                case .request(let target, let operation, let body):
                    self.buffers[id] = nil
                    self.respond(await self.answer(target, operation, body), id: id)
                    return
                case .incomplete: break
                }
                if done || error != nil { self.remove(id) } else { self.receive(id) }
            }
        }
    }
    private func respond(_ value: Object, id: UUID) {
        guard let connection = connections[id], let data = Self.response(value) else { remove(id); return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in Task { @MainActor in self?.remove(id) } })
    }
    #else
    // Linux (ymuxd): the same listener on POSIX sockets.
    private let server: LoopbackHTTPServer
    var endpoint: String { "http://127.0.0.1:\(server.port)" }
    init() throws {
        server = try LoopbackHTTPServer()
        let token = token
        server.parse = { Self.parse($0, token: token) }
        server.handle = { [weak self] target, operation, body in await self?.answer(target, operation, body) ?? [:] }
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
    /// The answer to one request: JSON, then the connection closes.
    nonisolated static func response(_ value: Object) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        var data = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8); data.append(body)
        return data
    }
    /// The request's answer, or its error as `{"error": …}`.
    private func answer(_ target: String, _ operation: String, _ body: Object) async -> Object {
        do { return try await onRequest?(target, operation, body) ?? [:] }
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

// Keep the original internal name for the Claude regression tests and socket parser.
typealias ClaudeTransport = TerminalCLITransport
