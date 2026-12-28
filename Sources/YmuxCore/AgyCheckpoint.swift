import Foundation
#if os(macOS)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// agy's diagnostic JSONL abbreviates long messages. ACP session/load replays
/// them in full without a prompt, new conversation or access to credentials.
enum AgyCheckpoint {
    static func conversation(_ session: Session, executable: String, environment: [String: String]) throws -> Object {
        let thread = session.threadID
        if thread == "agy-new-" + session.id { return ["threadId": thread, "messages": []] }
        let failure = YmuxError.message("Antigravity couldn't replay this conversation. Check agy and retry. The previous provider was kept.")
        guard UUID(uuidString: thread) != nil else { throw failure }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["acp"]
        process.currentDirectoryURL = URL(fileURLWithPath: session.workspace)
        process.environment = environment.filter { !$0.key.hasPrefix("YMUX_AGY_") }
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        input.throwsWithoutReader()
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            try? output.fileHandleForReading.close()
        }
        func request(_ id: Int, _ method: String, _ params: Object) throws {
            let message: Object = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
            var data = try JSONSerialization.data(withJSONObject: message)
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        }
        try request(1, "initialize", ["protocolVersion": 1, "clientCapabilities": ["terminal": false]])
        let deadline = Date().addingTimeInterval(45)
        var buffer = Data(), loading = false, messages = [Object]()
        while Date() < deadline {
            try Task.checkCancellation()
            var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&fd, 1, 100) > 0 else { continue }
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw failure }
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                guard let packet = try JSONSerialization.jsonObject(with: line) as? Object else { throw failure }
                if let method = packet["method"] as? String {
                    // This reader doesn't offer filesystem or permission handling.
                    guard packet["id"] == nil else { throw failure }
                    let params = object(packet["params"])
                    guard loading, method == "session/update", string(params["sessionId"]) == thread else { continue }
                    if let message = visible(object(params["update"])) { messages.append(message) }
                } else {
                    guard packet["error"] == nil, packet["result"] is Object, let id = packet["id"] as? Int else { throw failure }
                    if !loading, id == 1 {
                        loading = true
                        try request(2, "session/load", ["sessionId": thread, "cwd": session.workspace, "mcpServers": []])
                    } else if loading, id == 2 {
                        guard messages.contains(where: { string($0["role"]) == "user" }) else { throw failure }
                        return ["threadId": thread, "messages": messages]
                    } else { throw failure }
                }
            }
        }
        throw failure
    }

    /// Select the visible ACP events. Thoughts, provider metadata, credentials
    /// and session configuration aren't part of a conversation handoff.
    static func visible(_ update: Object) -> Object? {
        let event = string(update["sessionUpdate"])
        switch event {
        case "user_message_chunk", "agent_message_chunk":
            let content = object(update["content"])
            let user = event == "user_message_chunk"
            var text = string(content["text"])
            if user, let start = text.range(of: "\n\n<ymux-application-context>\n", options: .backwards),
               text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("</ymux-application-context>") {
                text = String(text[..<start.lowerBound])
            }
            let visible: Any = content["text"] is String ? text as Any : content.filter { $0.key != "_meta" }
            return ["role": user ? "user" : "assistant", "content": visible]
        case "tool_call", "tool_call_update":
            var tool = update.filter { ["toolCallId", "name", "title", "status", "rawInput", "content"].contains($0.key) }
            tool["role"] = "tool"
            return tool
        default: return nil
        }
    }
}
