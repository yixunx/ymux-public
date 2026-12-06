import Foundation
#if canImport(Network)
import Network
#endif

/// A session-scoped terminal connection. The coordinator remains the owner of
/// thread creation, dynamic tools and subscriptions when the TUI uses /clear.
@MainActor final class TerminalRelay {
    let sessionID: String
    var onRequest: ((String, Object) async throws -> Object)?
    var onResponse: ((Object) async -> Void)?
    var onRequestCompleted: ((String) -> Void)?
    var initializeResult: Object = [:]
    /// Connections that sent `initialize`; only they get requests and notifications.
    private var initialized: Set<UUID> = []
    private static let messageLimit = rpcMaximumMessageSize
    #if canImport(Network)
    private let listener: NWListener
    private var connections: [UUID: NWConnection] = [:]
    private var fragments: [UUID: Data] = [:]
    var endpoint: String { "ws://127.0.0.1:\(listener.port!.rawValue)" }

    init(sessionID: String, token: String) throws {
        self.sessionID = sessionID
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true; websocket.maximumMessageSize = Self.messageLimit
        websocket.setClientRequestHandler(.main) { _, headers in
            let authorized = headers.contains { $0.name.lowercased() == "authorization" && $0.value == "Bearer \(token)" }
            return .init(status: authorized ? .accept : .reject, subprotocol: nil)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
    }
    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var waiting = true
            listener.stateUpdateHandler = { state in
                guard waiting else { return }
                switch state {
                case .ready: waiting = false; continuation.resume()
                case .failed(let error): waiting = false; continuation.resume(throwing: error)
                case .cancelled: waiting = false; continuation.resume(throwing: YmuxError.message("Terminal connection cancelled"))
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }
    func stop() {
        listener.cancel()
        for c in connections.values { c.cancel() }
        connections.removeAll(); initialized.removeAll(); fragments.removeAll()
    }
    private func accept(_ connection: NWConnection) {
        let id = UUID(); connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                switch state {
                case .ready: self?.receive(id)
                case .failed, .cancelled: self?.remove(id)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }
    private func remove(_ id: UUID) {
        connections.removeValue(forKey: id)?.cancel(); initialized.remove(id); fragments.removeValue(forKey: id)
    }
    private func receive(_ id: UUID) {
        connections[id]?.receiveMessage { [weak self] data, context, complete, error in
            Task { @MainActor in
                guard let self, self.connections[id] != nil else { return }
                if error != nil { self.remove(id); return }
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if metadata?.opcode == .close { self.remove(id); return }
                if metadata?.opcode == .ping || metadata?.opcode == .pong { self.receive(id); return }
                if let data {
                    var bytes = self.fragments.removeValue(forKey: id) ?? Data(); bytes.append(data)
                    guard bytes.count <= Self.messageLimit else { self.remove(id); return }
                    if complete {
                        guard let body = try? JSONSerialization.jsonObject(with: bytes) as? Object else { self.remove(id); return }
                        Task { await self.handle(body, connectionID: id) }
                    } else { self.fragments[id] = bytes }
                }
                self.receive(id)
            }
        }
    }
    private func send(_ body: Object, to id: UUID) {
        guard let connection = connections[id] else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "ymux-json", metadata: [metadata])
        connection.send(content: Data(jsonText(body).utf8), contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil { Task { @MainActor in self?.remove(id) } }
        })
    }
    deinit { listener.cancel(); for c in connections.values { c.cancel() } }
    #else
    // Linux (ymuxd): the same server on POSIX sockets (LoopbackWebSocketServer), with the
    // same token check, message limit and automatic pongs.
    private let server: LoopbackWebSocketServer
    private var connections: [UUID: LoopbackWebSocket] = [:]
    var endpoint: String { "ws://127.0.0.1:\(server.port)" }

    init(sessionID: String, token: String) throws {
        self.sessionID = sessionID
        let expected = "Bearer \(token)"
        server = try LoopbackWebSocketServer(maximumMessageSize: Self.messageLimit) { $0["authorization"] == expected }
        server.onConnection = { [weak self] socket in self?.accept(socket) }
    }
    /// The socket listens from `init`; this starts accepting.
    func start() async throws { server.start() }
    func stop() {
        server.stop()
        for c in connections.values { c.close() }
        connections.removeAll(); initialized.removeAll()
    }
    private func accept(_ socket: LoopbackWebSocket) {
        let id = UUID(); connections[id] = socket
        // Reads one whole message at a time, off the main thread; each is handled in its
        // own task, as on macOS. A failed read (closed, broken or over the limit) ends it.
        Task { [weak self] in
            while let data = try? await socket.receive() {
                guard let self, self.connections[id] != nil else { return }
                guard let body = try? JSONSerialization.jsonObject(with: data) as? Object else { self.remove(id); return }
                Task { await self.handle(body, connectionID: id) }
            }
            self?.remove(id)
        }
    }
    private func remove(_ id: UUID) {
        connections.removeValue(forKey: id)?.close(); initialized.remove(id)
    }
    /// Queued in order on the connection's writes queue; a failed write drops it.
    private func send(_ body: Object, to id: UUID) {
        connections[id]?.enqueue(jsonText(body)) { [weak self] error in
            if error != nil { Task { @MainActor in self?.remove(id) } }
        }
    }
    deinit { for c in connections.values { c.close() } }
    #endif

    private func handle(_ body: Object, connectionID: UUID) async {
        let method = string(body["method"])
        if method == "initialize", let id = body["id"] {
            guard !initialized.contains(connectionID) else { send(["id": id, "error": ["code": -32600, "message": "Already initialized"]], to: connectionID); return }
            initialized.insert(connectionID); send(["id": id, "result": initializeResult], to: connectionID); return
        }
        guard initialized.contains(connectionID) else { remove(connectionID); return }
        if method == "initialized" { return }
        guard let id = body["id"] else { return }
        if method.isEmpty { await onResponse?(body); return }
        do {
            guard let onRequest else { throw YmuxError.message("ymux is disconnected") }
            let result = try await onRequest(method, object(body["params"]))
            send(["id": id, "result": result], to: connectionID)
            onRequestCompleted?(method)
        } catch {
            let message = error is CodexRPCError ? "Server is draining; retry after reconnecting" : error.localizedDescription
            send(["id": id, "error": ["code": -32600, "message": message]], to: connectionID)
        }
    }
    func broadcast(_ body: Object) {
        for id in initialized { send(body, to: id) }
    }
}
