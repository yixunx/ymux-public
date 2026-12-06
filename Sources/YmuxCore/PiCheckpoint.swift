import Foundation

/// The active branch returned by pi's SessionManager.
/// Copy visible messages only: system prompts, reasoning and extension-private
/// state do not become another harness's conversation.
enum PiCheckpoint {
    static func conversation(_ value: Object) throws -> Object {
        guard let entries = value["entries"] as? [Object], !string(value["threadId"]).isEmpty else { throw YmuxError.message("Pi did not return its active conversation branch") }
        let messages = entries.compactMap { entry -> Object? in
            var source: Object
            switch string(entry["type"]) {
            case "message": source = object(entry["message"])
            case "custom_message" where entry["display"] as? Bool == true:
                source = ["role": "custom", "content": entry["content"] ?? "", "customType": string(entry["customType"])]
            default: return nil
            }
            let role = string(source["role"])
            guard ["user", "assistant", "toolResult", "bashExecution", "custom"].contains(role) else { return nil }
            if role == "bashExecution" {
                return ["role": role, "command": string(source["command"]), "output": string(source["output"]), "exitCode": source["exitCode"] ?? NSNull(), "cancelled": source["cancelled"] as? Bool ?? false]
            }
            let blocks: [Object]
            if let text = source["content"] as? String { blocks = [["type": "text", "text": text]] }
            else { blocks = (source["content"] as? [Object] ?? []).compactMap { block in
                let keys: [String]
                switch string(block["type"]) {
                case "text": keys = ["type", "text"]
                case "image": keys = ["type", "data", "mimeType"]
                case "toolCall": keys = ["type", "id", "name", "arguments"]
                default: return nil
                }
                return block.filter { keys.contains($0.key) }
            } }
            guard !blocks.isEmpty || !string(source["errorMessage"]).isEmpty else { return nil }
            var message: Object = ["role": role, "content": blocks]
            for key in ["toolCallId", "toolName", "isError", "errorMessage", "stopReason", "customType"] where source[key] != nil { message[key] = source[key] }
            if entry["id"] != nil { message["entryId"] = entry["id"] }
            return message
        }
        return ["threadId": string(value["threadId"]), "messages": messages]
    }
}
