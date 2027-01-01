import Foundation
import YmuxProtocol

/// One `pi --mode rpc` process. ymux's extension does in it what it does in Pi's terminal (prompts, tools, turns),
/// so this only shows the conversation, from Pi's own events, and answers what extensions ask.
@MainActor final class HeadlessPi: HeadlessAgent {
    private let id: String
    private weak var model: Coordinator?
    private let process: JSONLineProcess
    private var stopping = false, message = ""
    private var compactReason: String?
    private(set) var compacting = false
    private var historyRequest: String?
    private var stats: [String: (UncheckedObject?) -> Void] = [:]
    /// Extension dialogs Pi waits for, by the ID it gave them.
    private var dialogs: Set<String> = []

    init(_ session: Session, plan: LaunchPlan, model: Coordinator) throws {
        id = session.id; self.model = model
        process = JSONLineProcess(plan)
        process.onLine = { [weak self] in self?.received($0) }
        process.onExit = { [weak self] status, errors in
            guard let self, !self.stopping else { return }
            self.closeDialogs(cancelling: false)
            (self.model?.terminals as? AgentRuns)?.ended(self, self.id, status: status, output: errors)
        }
        try process.start()
        if let record = plan.processRecord { FileManager.default.createFile(atPath: record + String(process.pid), contents: nil) }
    }
    var isRunning: Bool { process.isRunning && !stopping }
    func stop(gracefully: Bool) { closeDialogs(cancelling: false); stopping = true; process.stop(gracefully: gracefully) }
    /// Its extension asks for commands itself. Stopping the turn also ends the dialogs it waits in.
    func wake() { if model?.claudeCommands[id]?.contains(where: { string($0["operation"]) == "interrupt" }) == true { closeDialogs(cancelling: true) } }
    func askForHistory() {
        let key = UUID().uuidString
        historyRequest = key
        process.send(["type": "get_messages", "id": key])
    }

    func refreshStats() async {
        guard let model else { return }
        let log = model.ledger(id), call = log.meter.callID
        let key = UUID().uuidString
        let response: UncheckedObject? = await withCheckedContinuation { continuation in
            stats[key] = { continuation.resume(returning: $0) }
            process.send(["type": "get_session_stats", "id": key])
            Task { [self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                stats.removeValue(forKey: key)?(nil)
            }
        }
        guard let response, model.callLedgers[id] === log, log.meter.callID == call, !Task.isCancelled else { return }
        log.piStats(response.value)
    }

    static func compaction(_ event: Object, reason: String?) -> AgentFeedItem {
        let error = string(event["errorMessage"])
        if !error.isEmpty { return AgentFeedItem(kind: .status, text: "Compaction failed: " + String(error.prefix(500)), title: "Error") }
        if event["aborted"] as? Bool == true { return AgentFeedItem(kind: .status, text: "Compaction aborted") }
        let result = object(event["result"])
        var details = [String]()
        if let before = result["tokensBefore"] as? Int {
            var counts = ContextUsage.label(before)
            if let after = result["estimatedTokensAfter"] as? Int { counts += " → ≈" + ContextUsage.label(after) }
            details.append(counts + " tokens")
        }
        if let trigger = event["reason"] as? String ?? reason { details.append(trigger) }
        var item = AgentFeedItem(kind: .compaction, title: "Context compacted", subtitle: details.joined(separator: " · "), timestampKnown: true)
        if !string(result["summary"]).isEmpty { item.hasSummary = true }
        return item
    }

    private func received(_ m: Object) {
        let boxed = UncheckedObject(m)
        switch string(m["type"]) {
        case "response" where string(m["command"]) == "get_session_stats":
            stats.removeValue(forKey: string(m["id"]))?(UncheckedObject(object(m["data"])))
        case "response" where string(m["command"]) == "get_messages":
            guard let key = historyRequest, key == m["id"] as? String, let feed = model?.sessionFeeds[id] else { return }
            historyRequest = nil
            feed.items = []
            let rows = object(m["data"])["messages"] as? [Object] ?? []
            let log = model?.ledger(id)
            let backfill = log?.calls.isEmpty == true
            log?.pi = PiSystemPrompt()
            for row in rows {
                feed.addPiMessage(row)
                if backfill || string(row["role"]) == "system" { model?.piMessage(row, id: id, history: true) }
            }
            for at in feed.items.indices where feed.items[at].toolStatus == .inProgress { feed.items[at].toolStatus = .completed }
            feed.running = []; feed.activeStatus = nil
            model?.finishFeedHistory(feed, items: feed.items)
        case "agent_start": model?.ledger(id).begin(); model?.feed(id) { $0.beginTurn() }
        case "agent_end": model?.finishCalls(id); closeDialogs(cancelling: true); model?.feed(id) { $0.settle() }
        case "message_start": message = UUID().uuidString
        case "message_update":
            let event = object(m["assistantMessageEvent"]), key = message + "#\(event["contentIndex"] as? Int ?? 0)"
            switch string(event["type"]) {
            case "text_delta": model?.feed(id) { $0.stream(string(event["delta"]), id: key, kind: .assistant) }
            case "thinking_delta": model?.feed(id) { $0.stream(string(event["delta"]), id: key, kind: .thought) }
            default: break
            }
        case "message_end":
            let key = message
            model?.piMessage(object(m["message"]), id: id, history: false)
            model?.feed(id) { $0.addPiMessage(object(boxed.value["message"]), id: key) }
        case "tool_execution_start":
            let start = Date()
            model?.feed(id) { $0.startPiCall(string(m["toolName"]), id: string(m["toolCallId"]), input: object(boxed.value["args"]), at: start) }
        case "tool_execution_update": model?.feed(id) { $0.setPiResult(string(m["toolCallId"]), object(boxed.value["partialResult"]), done: false, failed: false) }
        case "tool_execution_end":
            let tool = string(m["toolCallId"])
            model?.ledger(id).tool(tool, string(m["toolName"]))
            model?.feed(id) { feed in
                feed.setPiResult(tool, object(boxed.value["result"]), done: true, failed: m["isError"] as? Bool == true)
                if let i = feed.items.lastIndex(where: { $0.id == tool }) { feed.items[i].durationMs = m["durationMs"] as? Int }
            }
        case "compaction_start": compacting = true; compactReason = m["reason"] as? String
        case "compaction_end":
            compacting = false
            let item = Self.compaction(m, reason: compactReason)
            compactReason = nil
            if item.kind == .compaction {
                model?.ledger(id).resetSegment()
                model?.ledger(id).document("Compaction summary", string(object(m["result"])["summary"]), source: "Pi", itemID: item.id)
            }
            model?.feed(id) { $0.upsert(item) }
        case "extension_ui_request": extensionAsks(m)
        default: break
        }
    }

    // MARK: Dialogs of its extensions

    private func extensionAsks(_ m: Object) {
        let dialog = string(m["id"]), text = string(m["message"])
        switch string(m["method"]) {
        case "confirm", "select", "input", "editor":
            dialogs.insert(dialog)
            model?.showHeadlessRequest(Attention(id: key(dialog), wireID: dialog, method: Attention.piDialog, params: m, sessionID: id, generation: 0), asks: string(m["title"]))
            // Pi goes on by itself then, and doesn't say so.
            if let limit = m["timeout"] as? Double, limit > 0 {
                Task { [weak self] in try? await Task.sleep(nanoseconds: UInt64(limit * 1e6)); self?.close(dialog) }
            }
        case "notify" where !text.isEmpty:
            let failed = string(m["notifyType"]) == "error"
            model?.feed(id) { $0.upsert(AgentFeedItem(id: dialog, kind: .status, text: text, title: failed ? "Error" : "Pi", timestampKnown: true)) }
        default: break
        }
    }
    func answer(_ request: Attention, _ response: Object) async throws {
        let dialog = string(request.wireID)
        guard dialogs.contains(dialog) else { throw YmuxError.message("This request is no longer open.") }
        reply(dialog, try AgentRequestCard.piResponse(response, to: request.params))
        close(dialog)
    }
    private func key(_ dialog: String) -> String { "pi:\(id):\(dialog)" }
    private func reply(_ dialog: String, _ fields: Object) { process.send(["type": "extension_ui_response", "id": dialog].merging(fields) { $1 }) }
    private func close(_ dialog: String) {
        guard dialogs.remove(dialog) != nil else { return }
        model?.closeHeadlessRequest(key(dialog), session: id)
    }
    private func closeDialogs(cancelling: Bool) {
        for dialog in dialogs { if cancelling { reply(dialog, ["cancelled": true]) }; close(dialog) }
    }
}

@MainActor extension Coordinator {
    func piMessage(_ row: Object, id: String, history: Bool) {
        let log = ledger(id)
        switch string(row["role"]) {
        case "user":
            if history { log.begin() }
            log.interrupt()
            log.injection(SessionFeed.resultText(row["content"]))
        case "system": log.pi.apply(row); log.interrupt()
        case "toolResult": log.tool(string(row["toolCallId"]), string(row["toolName"]))
        case "assistant":
            guard let call = InspectionCall(pi: row, turn: log.turn, fallback: UUID().uuidString) else { return }
            let used = call.total ?? call.prompt + call.output
            if history { log.record(call, used: used) }
            else { recordCall(call, for: id, used: used) }
        default: break
        }
    }
}
