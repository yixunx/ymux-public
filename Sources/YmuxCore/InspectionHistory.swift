import Foundation
import YmuxProtocol

extension CallLedger {
    /// Only finalized transcript messages have reliable output. Assistant blocks
    /// in the live stream can carry placeholders and never enter this path.
    func claudeHistory(_ row: Object) {
        guard row["isSidechain"] as? Bool != true, string(row["parent_tool_use_id"]).isEmpty else { return }
        let message = object(row["message"])
        switch string(row["type"]) {
        case "user":
            let content = message["content"]
            let results = (content as? [Object] ?? []).filter { string($0["type"]) == "tool_result" }
            if results.isEmpty {
                begin()
                injection(SessionFeed.resultText(content))
            } else {
                for result in results {
                    let id = string(result["tool_use_id"])
                    tool(id, claudeToolNames.removeValue(forKey: id) ?? "Tool")
                }
            }
        case "system" where string(row["subtype"]) == "compact_boundary": resetSegment()
        case "assistant":
            for block in message["content"] as? [Object] ?? [] where string(block["type"]) == "tool_use" {
                let id = string(block["id"])
                if !id.isEmpty, claudeToolNames.count < 400 {
                    claudeToolNames[id] = SessionFeed.claudeToolName(string(block["name"]))
                }
            }
            guard let stop = message["stop_reason"] as? String,
                  var sample = InspectionCall(claude: object(message["usage"]), id: string(message["id"]), turn: turn, stop: stop, ttft: nil) else { return }
            sample.model = message["model"] as? String
            record(sample, claude: true)
        default: break
        }
    }

    /// Rollouts record usage after tool output. Don't pair those lines with that
    /// call or guess a tool identity. No rollout contents cross the host boundary.
    nonisolated static func codexHistory(_ url: URL) -> [InspectionCall] {
        guard url.pathExtension == "jsonl", (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return [] }
        var calls = [InspectionCall](), turn = UUID().uuidString
        guard var rows = try? TranscriptRows(url, claude: false) else { return [] }
        while let row = try? rows.next() {
            let payload = object(row["payload"])
            if string(row["type"]) == "compacted" || string(payload["type"]) == "thread_rolled_back" { calls.removeAll() }
            if let id = payload["turn_id"] as? String { turn = id }
            guard string(payload["type"]) == "token_count" else { continue }
            let info = object(payload["info"]), last = object(info["last_token_usage"])
            guard let input = last["input_tokens"] as? Int, let out = last["output_tokens"] as? Int else { continue }
            let total = object(info["total_token_usage"])["total_tokens"] as? Int
            let id = total.map { "\(turn):\($0)" } ?? UUID().uuidString
            if calls.last?.id == id { continue }
            var call = InspectionCall(id: id, turnID: turn, prompt: input, output: out)
            call.cacheRead = last["cached_input_tokens"] as? Int
            call.reasoning = last["reasoning_output_tokens"] as? Int
            call.total = last["total_tokens"] as? Int
            call.ceiling = info["model_context_window"] as? Int
            calls.append(call)
        }
        return calls
    }
}

@MainActor extension Coordinator {
    func backfillCodex(_ session: Session, log: CallLedger) async {
        guard let result = try? await client.call("thread/read", ["threadId": session.threadID, "includeTurns": false], timeout: 3),
              let path = object(result["thread"])["path"] as? String else { return }
        let rows = await Task.detached(priority: .utility) { CallLedger.codexHistory(URL(fileURLWithPath: path)) }.value
        guard view.session(session.id)?.threadID == log.thread, log.calls.isEmpty else { return }
        for call in rows { log.record(call) }
    }
}
