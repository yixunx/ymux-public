import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public typealias Object = [String: Any]
public enum YmuxError: LocalizedError {
    case message(String)
    public var errorDescription: String? { if case .message(let s) = self { return s }; return nil }
}
/// An instruction was refused, so it didn't reach the agent and sending it again
/// can't repeat anything. A timeout or a dropped connection is not this: the
/// request may have arrived.
protocol NothingDelivered: Error {}
public enum CodexRPCError: LocalizedError, NothingDelivered {
    case serverDraining
    public var errorDescription: String? { "Codex is finishing shutdown. Waiting for its current work to finish before reconnecting." }
    static func decode(_ value: Any) -> Error {
        let body = object(value)
        if body["code"] as? Int == -32600, string(body["message"]).hasPrefix("Server is draining;") { return Self.serverDraining }
        return CodexRefused(message: jsonText(value), code: body["code"] as? Int)
    }
}
/// Codex answered a request with an error.
struct CodexRefused: LocalizedError, NothingDelivered {
    let message: String
    var code: Int?
    /// An internal error, such as a failed read of its storage, isn't about the request.
    var mayPass: Bool { code == -32603 }
    var errorDescription: String? { message }
}
public func object(_ value: Any?) -> Object { value as? Object ?? [:] }
public func string(_ value: Any?) -> String { value as? String ?? "" }
public func jsonText(_ value: Any) -> String {
    guard let d = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]), let s = String(data: d, encoding: .utf8) else { return "{}" }; return s
}

@MainActor public final class RPCClient {
    private var socket: RPCSocket?
    /// How a connection is opened. nil: URLSession on macOS, `LoopbackWebSocket` on Linux,
    /// where URLSession's WebSocket needs a libcurl Ubuntu 22.04 doesn't have. Tests set it
    /// to run the same client against the loopback one on macOS.
    var openSocket: ((URLRequest) async throws -> RPCSocket)?
    private var connecting = 0
    private var sequence = 0
    private var pending: [Int: CheckedContinuation<Object, Error>] = [:]
    private var receiver: Task<Void, Never>?
    public var onNotification: ((String, Object) -> Void)?
    public var onRequest: ((Any, String, Object) async -> Void)?
    public var onDisconnect: ((String) -> Void)?
    public var onServerDraining: (() -> Void)?
    public private(set) var connected = false { didSet { if connected != oldValue { onConnectedChange?() } } }
    /// Called when `connected` changes (the coordinator's `view` shows it).
    public var onConnectedChange: (() -> Void)?
    public private(set) var initializeResult: Object = [:]
    public private(set) var clientIdentity: CodexClientIdentity?
    public private(set) var identityMismatch = false
    let ymuxVersion: String
    var logIdentityMismatch: (String) -> Void = { NSLog("%@", $0) }

    public init(ymuxVersion: String = "development") { self.ymuxVersion = ymuxVersion }

    public func connect(endpoint: String, token: String, identity: CodexClientIdentity = .codexDefault) async throws {
        disconnect()
        guard let url = URL(string: endpoint), url.host == "127.0.0.1" else { throw YmuxError.message("Only a private loopback host is supported") }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        connecting += 1; let attempt = connecting
        let ws: RPCSocket
        if let openSocket { ws = try await openSocket(request) } else {
            #if os(Linux)
            ws = try await LoopbackWebSocket.connect(request)
            #else
            // Thread resume responses and tool-output notifications can exceed the
            // URLSession default (1 MiB); the socket keeps a 64 MiB ceiling.
            ws = URLSessionRPCSocket(request)
            #endif
        }
        // Opening can wait (Linux, tests): a disconnect or another connect meanwhile wins.
        guard attempt == connecting else { ws.close(); throw YmuxError.message("Disconnected; pending action outcome may be unknown") }
        socket = ws
        // Receive and decode off the main thread, then handle each message on the
        // main actor in arrival order: the loop waits for one before the next (#121).
        receiver = Task.detached { [weak self] in
            do {
                while !Task.isCancelled {
                    let data = try await ws.receive()
                    guard let body = try JSONSerialization.jsonObject(with: data) as? Object else { continue }
                    let decoded = Decoded(body: body)
                    guard await self?.handle(decoded, from: ws) == true else { return }
                }
            } catch {
                await self?.receiveFailed(error, from: ws)
            }
        }
        let result = try await call("initialize", [
            "clientInfo": ["name": identity.initializeName, "title": "ymux", "version": ymuxVersion],
            "capabilities": ["experimentalApi": true],
        ])
        try await notify("initialized", [:])
        guard socket === ws else { throw YmuxError.message("Disconnected during Codex initialization") }
        initializeResult = result
        clientIdentity = identity
        if let userAgent = result["userAgent"] as? String, !userAgent.hasPrefix(identity.initializeName + "/") {
            reportIdentityMismatch(expected: identity.initializeName, field: "initialize User-Agent", actual: userAgent)
        }
        connected = true
    }

    private func reportIdentityMismatch(expected: String, field: String, actual: String) {
        guard !identityMismatch else { return }
        identityMismatch = true
        logIdentityMismatch("Codex expected client identity \(expected), but \(field) was \(jsonText(actual)). Restart ymux's Codex service and check the installed Codex version if this persists.")
    }
    /// A decoded message handed from the receive loop to the main actor.
    private struct Decoded: @unchecked Sendable { let body: Object }
    /// Returns false when the socket was replaced and the loop should stop.
    private func handle(_ decoded: Decoded, from ws: RPCSocket) -> Bool {
        let body = decoded.body
        guard socket === ws else { return false }
        if let method = body["method"] as? String {
            let params = object(body["params"])
            if let id = body["id"] {
                Task { await self.onRequest?(id, method, params) }
            } else { onNotification?(method, params) }
        } else if let id = body["id"] as? Int, let continuation = pending.removeValue(forKey: id) {
            if let error = body["error"] {
                let failure = CodexRPCError.decode(error)
                if case CodexRPCError.serverDraining = failure { onServerDraining?() }
                continuation.resume(throwing: failure)
            }
            else { continuation.resume(returning: object(body["result"])) }
        }
        return true
    }
    private func receiveFailed(_ error: Error, from ws: RPCSocket) {
        guard socket === ws else { return }
        connected = false; failPending(error); onDisconnect?(error.localizedDescription)
    }
    public func call(_ method: String, _ params: Object = [:], timeout: Double = 30) async throws -> Object {
        guard let ws = socket else { throw YmuxError.message("Codex is disconnected") }
        sequence += 1; let id = sequence
        let result: Object = try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            Task {
                do { try await ws.send(jsonText(["id": id, "method": method, "params": params])) }
                catch { self.pending.removeValue(forKey: id)?.resume(throwing: error) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.pending.removeValue(forKey: id)?.resume(throwing: YmuxError.message("\(method) timed out; outcome may be unknown"))
            }
        }
        if method == "thread/start", socket === ws, let expected = clientIdentity?.initializeName,
           let observed = object(result["thread"])["originator"] as? String, observed != expected {
            reportIdentityMismatch(expected: expected, field: "thread/start originator", actual: observed)
        }
        return result
    }
    public func notify(_ method: String, _ params: Object) async throws {
        guard let socket else { throw YmuxError.message("Disconnected") }
        try await socket.send(jsonText(["method": method, "params": params]))
    }
    public func respond(_ id: Any, result: Object) async throws {
        guard let socket else { throw YmuxError.message("Disconnected") }
        try await socket.send(jsonText(["id": id, "result": result]))
    }
    public func reject(_ id: Any, message: String) async {
        try? await socket?.send(jsonText(["id": id, "error": ["code": -32601, "message": message]]))
    }
    private func failPending(_ error: Error) { let all = pending.values; pending.removeAll(); for c in all { c.resume(throwing: error) } }
    public func disconnect() {
        receiver?.cancel(); receiver = nil
        connecting += 1
        socket?.close(); socket = nil; connected = false
        clientIdentity = nil; identityMismatch = false
        failPending(YmuxError.message("Disconnected; pending action outcome may be unknown"))
    }
}

extension YmuxError {
    /// For the Linux stubs of macOS-only parts (docs/architecture.md, "Module layout and portability").
    static func unsupportedOnLinux(_ feature: String) -> YmuxError { .message("\(feature) is not supported on Linux yet") }
}
