import Foundation

// Standalone, Foundation-only. No app startup, login shell or interpreter on the
// statusLine path. No collection of quota, credentials or tool payloads in logs.
typealias JSON = [String: Any]
struct Unavailable: Error {}

final class Connection {
    let endpoint: URL
    let binding: String
    let token: String
    let session: URLSession
    init?() {
        guard let path = ProcessInfo.processInfo.environment["YMUX_AGY_CONNECTION"],
              let bytes = FileManager.default.contents(atPath: path),
              let config = try? JSONSerialization.jsonObject(with: bytes) as? JSON,
              let url = config["url"] as? String, let endpoint = URL(string: url),
              endpoint.scheme == "http", endpoint.host == "127.0.0.1",
              let binding = config["binding"] as? String, let token = config["token"] as? String else { return nil }
        self.endpoint = endpoint; self.binding = binding; self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
    }
    func post(_ operation: String, _ body: JSON = [:]) async throws -> JSON {
        var request = URLRequest(url: endpoint.appendingPathComponent(operation))
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = operation == "result" ? 25 : 3
        request.httpBody = try JSONSerialization.data(withJSONObject: body.merging(["binding": binding]) { _, b in b })
        let (data, _) = try await session.data(for: request)
        guard let reply = try JSONSerialization.jsonObject(with: data) as? JSON, reply["error"] == nil else { throw Unavailable() }
        return reply
    }
}

// Only the final visible planner reply. Never send the full transcript, tool arguments,
// or a previous answer after an interrupted step. The hook runs in agy's own process tree.
func lastAnswer(_ payload: JSON) -> String? {
    guard let id = payload["conversationId"] as? String, UUID(uuidString: id) != nil else { return nil }
    let relative = "/.system_generated/logs/transcript.jsonl"
    let paths = [payload["transcriptPath"] as? String, (payload["artifactDirectoryPath"] as? String).map { $0 + relative }]
    guard let path = paths.compactMap({ $0 }).first(where: { $0.hasSuffix("/" + id + relative) }),
          let file = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? file.close() }
    guard let size = try? file.seekToEnd() else { return nil }
    try? file.seek(toOffset: size - min(1_048_576, size))
    guard let bytes = try? file.read(upToCount: 1_048_576), let line = bytes.split(separator: 10).last,
          let row = try? JSONSerialization.jsonObject(with: line) as? JSON,
          row["type"] as? String == "PLANNER_RESPONSE", row["status"] as? String == "DONE",
          let text = row["content"] as? String else { return nil }
    return String(text.prefix(200_000))
}

func write(_ json: JSON) {
    guard var bytes = try? JSONSerialization.data(withJSONObject: json) else { return }
    bytes.append(10)
    try? FileHandle.standardOutput.write(contentsOf: bytes)
}

/// One server per TUI. Keep accepting cancellation and ping while a tool waits.
actor Server {
    let connection: Connection
    var calls = [String: Task<Void, Never>]()
    init(_ connection: Connection) { self.connection = connection }
    func handle(_ request: JSON) async {
        let method = request["method"] as? String
        let params = request["params"] as? JSON ?? [:]
        if method == "notifications/cancelled", let id = params["requestId"] {
            calls.removeValue(forKey: String(describing: id))?.cancel()
            return
        }
        guard let id = request["id"] else { return }
        func respond(_ value: JSON) { write(["jsonrpc": "2.0", "id": id, "result": value]) }
        do {
            switch method {
            case "initialize":
                respond(["protocolVersion": params["protocolVersion"] as? String ?? "2025-03-26",
                         "capabilities": ["tools": JSON()], "serverInfo": ["name": "ymux", "version": "1"]])
            case "ping": respond([:])
            case "tools/list":
                let schemas = try await connection.post("agy-tools")
                respond(schemas)
                // Only after the reply has actually been written.
                _ = try? await connection.post("agy-linked")
            case "tools/call":
                let key = String(describing: id)
                guard calls[key] == nil else { throw Unavailable() }
                calls[key] = Task {
                    let result = await call(params)
                    if !Task.isCancelled {
                        calls[key] = nil
                        write(["jsonrpc": "2.0", "id": id, "result": result])
                    }
                }
            default:
                write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"] as JSON])
            }
        } catch {
            write(["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": "ymux connection unavailable"] as JSON])
        }
    }
    func call(_ params: JSON) async -> JSON {
        let callID = UUID().uuidString
        do {
            var arguments = params["arguments"] as? JSON ?? [:]
            arguments["toolSummary"] = nil // Added by agy to eager tools.
            _ = try await connection.post("tool", ["id": callID, "name": params["name"] as? String ?? "", "arguments": arguments])
            // Polling is read-only. A stalled or sleeping Mac can outlast the
            // HTTP connection. Never replay the tool itself on a lost response.
            var retries = 0
            while true {
                try Task.checkCancellation()
                let reply: JSON
                do {
                    reply = try await connection.post("result", ["id": callID])
                    retries = 0
                } catch let error as URLError where [.timedOut, .networkConnectionLost].contains(error.code) && retries < 2 {
                    retries += 1
                    continue
                }
                guard let result = reply["result"] as? JSON else { continue }
                let items = result["contentItems"] as? [JSON] ?? []
                return ["content": items.map { ["type": "text", "text": $0["text"] as? String ?? ""] },
                        "isError": result["success"] as? Bool != true]
            }
        } catch {
            if Task.isCancelled {
                Task.detached { _ = try? await self.connection.post("tool-abort", ["id": callID]) }
            }
            return ["content": [["type": "text", "text": "ymux connection lost. Check the outcome before retrying."]], "isError": true]
        }
    }
}

func run() async throws {
    guard let connection = Connection(), let operation = CommandLine.arguments.dropFirst().first else { return }
    switch operation {
    case "mcp":
        let server = Server(connection)
        let heartbeat = Task {
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                _ = try? await connection.post("poll")
            }
        }
        defer { heartbeat.cancel() }
        for try await line in FileHandle.standardInput.bytes.lines {
            if let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? JSON {
                await server.handle(request)
            }
        }
    case "hook", "status":
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? JSON else { return }
        if operation == "status" {
            let status = payload.filter { ["agent_state", "model", "conversation_id", "context_window", "tool_confirmation_pending"].contains($0.key) }
            _ = try? await connection.post("agy-status", status)
            print("ymux · " + (payload["agent_state"] as? String ?? "Antigravity"))
        } else {
            var event = payload.filter { ["conversationId", "rootConversationId", "hookEventName", "fullyIdle", "terminationReason", "invocationNum"].contains($0.key) }
            event["tool"] = (payload["toolCall"] as? JSON)?["name"]
            if payload["hookEventName"] as? String == "Stop" {
                // Stop can precede the final transcript flush. Bound this wait
                // to the short-lived hook process, never the app or statusLine.
                for delay: UInt64 in [0, 50, 150, 300] {
                    if delay > 0 { try await Task.sleep(nanoseconds: delay * 1_000_000) }
                    if let answer = lastAnswer(payload), !answer.isEmpty {
                        event["answer"] = answer
                        break
                    }
                }
                event["failed"] = !(payload["error"] as? String ?? "").isEmpty
            } else { event["lastUserInput"] = payload["lastUserInput"] }
            write((try? await connection.post("agy-hook", event)) ?? [:])
        }
    default: break
    }
}

try? await run()
