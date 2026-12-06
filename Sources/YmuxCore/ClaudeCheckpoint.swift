import Foundation

struct ClaudeCheckpointUpload {
    let id = UUID().uuidString
    let threadID: String
    let binding: String
    let startedAt = Date()
    var nextIndex = 0
    var data = Data()
}

extension Coordinator {
    /// Keep plugin requests below Claude's per-call limits, then publish a full
    /// checkpoint atomically. A failed upload never replaces the last good file.
    func receiveClaudeCheckpoint(_ session: Session, operation: String, body: Object) throws -> Object {
        let name = session.provider == .claude ? "Claude" : session.provider.title
        guard string(body["threadId"]) == session.threadID else { throw YmuxError.message("Checkpoint belongs to another \(name) conversation") }
        let binding = string(body["binding"])
        if operation == "checkpoint-start" {
            let upload = ClaudeCheckpointUpload(threadID: session.threadID, binding: binding)
            claudeCheckpoints[session.id] = upload
            return ["uploadId": upload.id]
        }
        guard var upload = claudeCheckpoints[session.id], upload.id == string(body["uploadId"]),
              upload.threadID == session.threadID, upload.binding == binding,
              Date().timeIntervalSince(upload.startedAt) < 120 else {
            throw YmuxError.message("\(name) checkpoint expired or changed; start a new checkpoint")
        }
        if operation == "checkpoint-chunk" {
            guard let index = body["index"] as? Int, index == upload.nextIndex,
                  let text = body["text"] as? String, !text.isEmpty, text.utf8.count <= 524288 else {
                throw YmuxError.message("\(name) checkpoint chunk is missing, too large or out of order")
            }
            guard upload.data.count + text.utf8.count <= 64 * 1024 * 1024 else {
                claudeCheckpoints[session.id] = nil
                throw YmuxError.message("\(name) checkpoint exceeds 64 MiB; native history remains available")
            }
            upload.data.append(contentsOf: text.utf8); upload.nextIndex += 1
            claudeCheckpoints[session.id] = upload
            return [:]
        }
        guard operation == "checkpoint-finish", let count = body["count"] as? Int, count == upload.nextIndex, count > 0 else {
            throw YmuxError.message("\(name) checkpoint is incomplete")
        }
        defer { claudeCheckpoints[session.id] = nil }
        guard let value = try JSONSerialization.jsonObject(with: upload.data) as? Object,
              string(value["threadId"]) == session.threadID, (session.provider == .pi ? value["entries"] is [Object] : value["messages"] is [Object]) else {
            throw YmuxError.message("Invalid \(name) checkpoint; previous checkpoint retained")
        }
        let data = session.provider == .pi ? try JSONSerialization.data(withJSONObject: PiCheckpoint.conversation(value), options: [.sortedKeys]) : upload.data
        let path = directory.appendingPathComponent("\(session.provider.rawValue)/\(session.id)/transcript.json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return ["path": path.path]
    }
}
