import Foundation

/// The prompt that starts a Claude turn, as a row of the conversation's history.
struct ClaudeTurnPrompt: Codable, Equatable {
    var turnID: String
    var row: String
}

/// How a Claude turn ended when its report never reached ymux (#384). The plugin saves each
/// turn's end as `claude/<session>/turn-ends/<turn>.json` before it reports it, and ymux
/// deletes the file once the turn is recorded and saved. A turn with no file is looked up in
/// the conversation's history, where only an explicit end counts (`ClaudeTurnHistory`).
@MainActor extension Coordinator {
    func claudeTurnEndsDirectory(_ id: String) -> URL { directory.appendingPathComponent("claude/\(id)/turn-ends") }

    /// Deletes the saved ends of these turns once everything up to now is on disk; until then
    /// a crash would lose the turn's outcome.
    func discardClaudeTurnEnds(_ id: String, turns: [String]) {
        let files = turns.filter(Self.isClaudeTurnID).map { claudeTurnEndsDirectory(id).appendingPathComponent($0 + ".json") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        Task {
            do { try await persistDurably() } catch { return }
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Records the turns whose reports were lost, at connect: the turn ymux believes is running,
    /// and those that followed it in the same conversation. Returns every file it looked at, for
    /// the caller to delete once this is saved: what wasn't used belongs to an older turn or
    /// another conversation.
    func recoverClaudeTurnEnds(_ index: Int) -> [URL] {
        let id = state.sessions[index].id, thread = state.sessions[index].threadID
        var (ends, files) = savedClaudeTurnEnds(id)
        ends = ends.filter { string($0.value["threadId"]) == thread }
        // Each step settles one turn. A file is used only if it's the running turn's, or if its
        // process saw it start after the last turn recorded here, so nothing older comes back.
        while true {
            let session = state.sessions[index]
            if let active = session.activeTurn {
                if let body = ends.removeValue(forKey: active) ?? claudeTurnEndFromHistory(session, turn: active) { recordTerminalTurnEnd(index, body) }
                else { returnLostTurn(id, turnID: active); observe("turn/completed", ["threadId": thread, "turn": ["id": active, "status": "interrupted", "items": []]]) }
                if state.sessions[index].activeTurn != nil { break }
            } else if let reported = session.reportedTurnID, !reported.isEmpty,
                      let next = ends.first(where: { string($0.value["previous"]) == reported && $0.key != reported }) {
                ends.removeValue(forKey: next.key)
                recordTerminalTurnEnd(index, next.value)
            } else { break }
        }
        return files
    }

    /// The turn ends saved for a session, by turn, and the files themselves. A file that isn't
    /// a whole turn end (cut off, too large, something else) is only listed.
    private func savedClaudeTurnEnds(_ id: String) -> (ends: [String: Object], files: [URL]) {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        let entries = (try? FileManager.default.contentsOfDirectory(at: claudeTurnEndsDirectory(id), includingPropertiesForKeys: Array(keys))) ?? []
        var ends: [String: Object] = [:], files: [URL] = []
        for file in entries {
            guard let values = try? file.resourceValues(forKeys: keys), values.isDirectory != true else { continue }
            files.append(file)
            let turn = file.deletingPathExtension().lastPathComponent
            guard values.isRegularFile == true, file.pathExtension == "json", Self.isClaudeTurnID(turn),
                  let size = values.fileSize, size <= Self.claudeTurnEndLimit, let data = try? Data(contentsOf: file),
                  let saved = (try? JSONSerialization.jsonObject(with: data)) as? Object,
                  string(saved["kind"]) == "completed", string(saved["turnId"]) == turn, !string(saved["threadId"]).isEmpty else { continue }
            // Only what a live report carries.
            ends[turn] = saved.filter { ["threadId", "turnId", "answer", "aborted", "reason", "model", "previous", "inputAck"].contains($0.key) }
        }
        return (ends, files)
    }
    nonisolated static func isClaudeTurnID(_ turn: String) -> Bool {
        !turn.isEmpty && turn.utf8.count <= 64 && turn.utf8.allSatisfy { $0 == UInt8(ascii: "-") || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }
    /// What `$.fs.write` accepts.
    nonisolated static let claudeTurnEndLimit = 4 << 20

    private func claudeTurnEndFromHistory(_ session: Session, turn: String) -> Object? {
        guard let prompt = session.claudeTurnPrompt, prompt.turnID == turn,
              let history = Self.claudeTranscriptURL(threadID: session.threadID, workspace: session.workspace, projects: claudeProjectsDirectory),
              let end = ClaudeTurnHistory.end(of: prompt.row, in: history) else { return nil }
        return ["threadId": session.threadID, "turnId": turn, "answer": end.answer, "aborted": false, "reason": "answer", "model": end.model]
    }
}

/// Whether Claude Code's own history says a turn finished with an answer (#384).
///
/// `$.session.messages()` can't tell: an API error is an ordinary assistant row there, and on
/// `--resume` Claude Code adds an assistant reply ("No response requested.") to a turn that was
/// killed. In the history file those are marked, and Claude Code writes `turn_duration` only
/// for a turn that ended with an answer (probed on 2.1.332: not for one that was interrupted,
/// killed, refused, out of tokens or ended by an API error). Anything else is no answer.
enum ClaudeTurnHistory {
    /// How a turn ended, as far as its history shows. Anything else isn't judged.
    enum Ending: Equatable {
        case answer(String, model: String)
        /// Claude Code ended it with an API error (#390): its last row is the error, a `<synthetic>`
        /// row with `isApiErrorMessage` (measured on 2.1.332 for a 401, a 400 and a 500 after its
        /// retries), with no `turn_duration` and nothing after it.
        case apiError
    }
    /// Claude Code's notice that a plugin above another passed one of its hooks over (#272):
    /// `<task-notification>\n<plugin>: its <event> hook was skipped. "<other>" runs first and sent
    /// the event on past it.\n</task-notification>`. It's queued once per process and hook and starts
    /// no turn; the next prompt takes it along (2.1.332, measured for #390). Shared with the plugin.
    static let skippedHookNotice = #"^<task-notification>\s*[^\n<]{1,200}: its [A-Za-z.]{1,80} hook was skipped\.[^\n<]{0,400}\s*</task-notification>\s*$"#
    private static let skippedHookNoticeExpression = try! NSRegularExpression(pattern: skippedHookNotice)
    static func isSkippedHookNotice(_ text: String) -> Bool {
        skippedHookNoticeExpression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The text of the API error a turn just ended with (#503), when the history's last row of the
    /// main conversation is Claude Code's `<synthetic>` error row: "API Error: 400 {…}". Reads the
    /// last 256 KB; nil when the row isn't there (yet) or another row follows it.
    static func lastAPIError(in history: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: history) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let window: UInt64 = 256 << 10
        guard (try? handle.seek(toOffset: size > window ? size - window : 0)) != nil, let data = try? handle.readToEnd() else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? Object else { continue }
            guard ["user", "assistant"].contains(string(entry["type"])), entry["isSidechain"] as? Bool != true else { continue }
            let message = object(entry["message"])
            guard string(entry["type"]) == "assistant", entry["isApiErrorMessage"] as? Bool == true else { return nil }
            let text = (message["content"] as? [Object] ?? []).filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined(separator: " ")
            return text.isEmpty ? nil : apiErrorSummary(text)
        }
        return nil
    }
    /// An API error short enough for an alert: 300 characters, and the error's name and the model
    /// it names when the cut would lose them (a gateway's `"errorName":"…:ModelNotSupported"`).
    static func apiErrorSummary(_ text: String, limit: Int = 300) -> String {
        let text = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit))
        var kept: [String] = []
        for key in ["errorName", "model"] {
            let expression = try! NSRegularExpression(pattern: "\"\(key)\"\\s*:\\s*\"([^\"]{1,160})\"")
            guard let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            let value = String(text[range])
            if !head.contains(value) { kept.append("\(key): \(value)") }
        }
        return head + "…" + (kept.isEmpty ? "" : " (" + kept.joined(separator: "; ") + ")")
    }
    /// The answer of a turn that finished with one (#384).
    static func end(of row: String, in history: URL) -> (answer: String, model: String)? {
        guard case .answer(let answer, let model) = ending(of: row, in: history) else { return nil }
        return (answer, model)
    }
    /// Reads the history from its end; a turn that doesn't start in the last 16 MB isn't judged.
    static func ending(of row: String, in history: URL) -> Ending? {
        guard let handle = try? FileHandle(forReadingFrom: history) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        for window in [UInt64(1 << 20), UInt64(16 << 20)] {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
            if let at = data.range(of: Data("\"uuid\":\"\(row)\"".utf8), options: .backwards) { return ending(of: row, lines: data, from: at.lowerBound) }
            if start == 0 { return nil }
        }
        return nil
    }
    private static func ending(of row: String, lines data: Data, from position: Data.Index) -> Ending? {
        let start = data[..<position].lastIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.startIndex
        var answer: (text: String, model: String)?, ended = false, failed = false, queued = 0, first = true
        for line in data[start...].split(separator: UInt8(ascii: "\n")) {
            // A line that's cut off could be anything.
            guard let entry = (try? JSONSerialization.jsonObject(with: Data(line))) as? Object else { return nil }
            if first {
                guard string(entry["uuid"]) == row, string(entry["type"]) == "user", entry["isSidechain"] as? Bool != true else { return nil }
                first = false; continue
            }
            if entry["isSidechain"] as? Bool == true { continue }
            let message = object(entry["message"])
            switch string(entry["type"]) {
            case "user":
                // Only tool results continue the turn. Another prompt, an interruption, a
                // compaction's summary or a follow-up Claude Code made itself isn't judged.
                let content = message["content"] as? [Object] ?? []
                guard !ended, !failed, !content.isEmpty, content.allSatisfy({ string($0["type"]) == "tool_result" }) else { return nil }
                answer = nil
            case "assistant":
                let model = string(message["model"])
                guard !ended, !failed else { return nil }
                // The turn's end, if nothing follows it.
                if model == "<synthetic>", entry["isApiErrorMessage"] as? Bool == true { failed = true; answer = nil; continue }
                guard model != "<synthetic>", entry["isApiErrorMessage"] as? Bool != true else { return nil }
                let text = (message["content"] as? [Object] ?? []).filter { string($0["type"]) == "text" }.map { string($0["text"]) }.joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                answer = string(message["stop_reason"]) == "end_turn" && !text.isEmpty ? (text, model) : nil
            case "system":
                let subtype = string(entry["subtype"])
                if subtype == "turn_duration" { guard !ended, !failed, answer != nil else { return nil }; ended = true }
                else if subtype == "compact_boundary" || subtype.hasPrefix("model_refusal") { return nil }
            case "queue-operation":
                // A plugin's skipped-hook notice starts no turn, wherever it is (#390).
                if isSkippedHookNotice(string(entry["content"])) { continue }
                queued = string(entry["operation"]) == "enqueue" ? queued + 1 : max(0, queued - 1)
            default: break
            }
        }
        // A message still queued, such as a background task's notification, would start another turn.
        guard queued == 0 else { return nil }
        if ended, let answer { return .answer(Coordinator.clippedReply(answer.text), model: answer.model) }
        return failed && !ended ? .apiError : nil
    }
}
