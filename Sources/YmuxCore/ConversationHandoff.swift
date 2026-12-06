import Foundation

extension Coordinator {
    static var handoffTools: [Object] {
        [["name": "ymux_read_handoff", "description": "Read the visible conversation preserved when this session changed providers. Start with the latest history_index (omit it), follow next_offset until null, and read earlier history entries when referenced. This reads only this session's immutable checkpoints, with no filesystem approval or execution.", "inputSchema": ["type": "object", "properties": ["history_index": ["type": "integer", "minimum": 0], "offset": ["type": "integer", "minimum": 0], "limit": ["type": "integer", "minimum": 1, "maximum": 16000]], "additionalProperties": false]]]
    }
    func readHandoff(_ session: Session, args: Object) throws -> Object {
        let history = session.conversationHistory ?? []
        let index = args["history_index"] as? Int ?? history.count - 1
        guard history.indices.contains(index) else { throw YmuxError.message("No checkpoint at this history index") }
        let root = directory.appendingPathComponent("handoffs/\(session.id)").resolvingSymlinksInPath().path + "/"
        let url = URL(fileURLWithPath: history[index].transcriptPath).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root) else { throw YmuxError.message("Checkpoint is outside this session's history") }
        let text = try String(contentsOf: url, encoding: .utf8)
        let characters = Array(text)
        let offset = args["offset"] as? Int ?? 0; let limit = args["limit"] as? Int ?? 12000
        guard offset >= 0, offset <= characters.count, (1...16000).contains(limit) else { throw YmuxError.message("Use a valid offset and a limit of 1–16000 characters") }
        let end = min(characters.count, offset + limit)
        return ["history_index": index, "history_count": history.count, "provider": history[index].provider.rawValue,
                "thread_id": history[index].threadID, "text": String(characters[offset..<end]), "next_offset": end < characters.count ? end : NSNull(), "total_characters": characters.count]
    }
}
