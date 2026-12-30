import Foundation
import YmuxProtocol

/// One `pi --mode rpc` process. ymux's extension does in it what it does in Pi's terminal (prompts, tools, turns),
/// so this only shows the conversation, from Pi's own events, and answers what extensions ask.
@MainActor final class HeadlessPi: HeadlessAgent {
    private let id: String
    private weak var model: Coordinator?
    private let process: JSONLineProcess
    private var stopping = false, message = ""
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
    func askForHistory() { process.send(["type": "get_messages", "id": "history"]) }

    private func received(_ m: Object) {
        let boxed = UncheckedObject(m)
        switch string(m["type"]) {
        case "response" where string(m["command"]) == "get_messages":
            guard let feed = model?.sessionFeeds[id] else { return }
            feed.items = []
            for row in object(m["data"])["messages"] as? [Object] ?? [] { feed.addPiMessage(row) }
            for at in feed.items.indices where feed.items[at].toolStatus == .inProgress { feed.items[at].toolStatus = .completed }
            feed.running = []; feed.activeStatus = nil
            model?.finishFeedHistory(feed, items: feed.items)
        case "agent_start": model?.feed(id) { $0.beginTurn() }
        case "agent_end": closeDialogs(cancelling: true); model?.feed(id) { $0.settle() }
        case "message_start": message = UUID().uuidString
        case "message_update":
            let event = object(m["assistantMessageEvent"]), key = message + "#\(event["contentIndex"] as? Int ?? 0)"
            switch string(event["type"]) {
            case "text_delta": model?.feed(id) { $0.stream(string(event["delta"]), id: key, kind: .assistant) }
            case "thinking_delta": model?.feed(id) { $0.stream(string(event["delta"]), id: key, kind: .thought) }
            default: break
            }
        case "message_end": let key = message; model?.feed(id) { $0.addPiMessage(object(boxed.value["message"]), id: key) }
        case "tool_execution_start": model?.feed(id) { $0.addPiCall(string(m["toolName"]), id: string(m["toolCallId"]), input: object(boxed.value["args"])) }
        case "tool_execution_update": model?.feed(id) { $0.setPiResult(string(m["toolCallId"]), object(boxed.value["partialResult"]), done: false, failed: false) }
        case "tool_execution_end": model?.feed(id) { $0.setPiResult(string(m["toolCallId"]), object(boxed.value["result"]), done: true, failed: m["isError"] as? Bool == true) }
        case "compaction_end": model?.feed(id) { $0.upsert(AgentFeedItem(kind: .compaction, title: "Context compacted", timestampKnown: true)) }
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
