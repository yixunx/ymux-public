import Foundation
import YmuxProtocol
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// One `claude -p` process with stream-json in both directions: the protocol under Claude's Agent SDK.
///
/// Out: `user` messages, answers to its `control_request`s (approvals, questions, ymux's tools) and requests of
/// ymux's own (interrupt, model). In: the conversation as it's written, when turns start and end, and its
/// background tasks. Each is what Claude Code itself says, so nothing has to be guessed as in a terminal.
@MainActor final class HeadlessClaude: HeadlessAgent {
    private let id: String, binding: String
    private weak var model: Coordinator?
    private let process: JSONLineProcess
    private var threadID: String {
        didSet { if threadID != oldValue { handed.removeAll() } }
    }
    /// Stream-json doesn't echo our input. Keep recent sends until JSONL catches up.
    private var handed: [AgentFeedItem] = []
    func handedUsers(for thread: String) -> [AgentFeedItem] { thread == threadID ? handed : [] }
    private var stopping = false
    private var requests: [String: (Result<UncheckedObject, Error>) -> Void] = [:]
    private var heartbeat: Task<Void, Never>?
    private var beating = false, lastCommand = ""
    /// Reports to ymux go one after the other.
    private var reports: Task<Void, Never>?

    private var pendingContext: String?
    private var usageStart: (id: String, usage: Object, ttft: Int?, model: String?)?
    private var turn: String?, interrupting = false, compacting = false
    /// Messages ymux wrote and Claude Code hasn't said it took: message → who waits for that.
    private var handing: [String: (Result<String, Error>) -> Void] = [:]
    /// `/clear` typed or asked for: it runs without a turn and ends in a new conversation.
    private var clearing: String?, clearedThread: String?, clearDone: ((Error?) -> Void)?
    private var tools: Set<String> = [], toolNames: [String: String] = [:], tasks: [(id: String, title: String)] = [], taskEnded = false
    /// What the conversation scheduled for itself, and why that may not be all of it. `Stop` says it in full at
    /// each turn's end; until the first one, a resumed conversation has what ymux saved of it.
    private var schedules: [ClaudeSchedule] = [], unknown: [String] = [], wakeupPrompts: Set<String> = []
    private let resumes: Bool
    private var answer = "", usedModel = "", row = "", mode = "", inputAck: String?
    private var applied: (model: String, effort: String)
    /// The folder it said it doesn't trust; once trusted, it starts again as soon as nothing runs.
    private var untrusted: ClaudeFolderTrust?, restarts = false

    init(_ session: Session, plan: LaunchPlan, model: Coordinator) throws {
        id = session.id; threadID = session.threadID; self.model = model
        guard let folder = model.claudePlugins[session.id] else { throw YmuxError.message("Prepare this Claude session before starting it") }
        binding = folder.lastPathComponent
        applied = (session.modelChoice?.model ?? "", session.modelChoice?.effort ?? "")
        resumes = plan.arguments.contains("--resume")
        process = JSONLineProcess(plan)
        process.onLine = { [weak self] in self?.received($0) }
        process.onExit = { [weak self] status, errors in self?.exited(status, errors) }
        process.onErrors = { [weak self] in self?.askForTrust($0) }
        try process.start()
        if let record = plan.processRecord { FileManager.default.createFile(atPath: record + String(process.pid), contents: nil) }
        Task { [weak self] in await self?.connect() }
    }
    var isRunning: Bool { process.isRunning && !stopping }

    // MARK: Starting and ending

    private func connect() async {
        do {
            let answer = try await control(["subtype": "initialize", "sdkMcpServers": ["ymux"], "hooks": ["Stop": [["hookCallbackIds": ["stop"]]]]], timeout: 60)
            mode = string(answer["current_permission_mode"])
            if resumes { row = await lastRow(); model?.ledger(id).resumed = true }
            let ready = try await tell("ready", ["threadId": threadID, "features": ["quiesce", "emptyPromptBox", "verbatim", "dialogs", "headless"]])
            if resumes {
                // What ymux saved counts if nothing was said since.
                let work = object(ready["work"])
                if !row.isEmpty, string(work["row"]) == row { schedules = (work["schedules"] as? [Object] ?? []).compactMap(ClaudeSchedule.init); unknown = work["unknown"] as? [String] ?? [] }
                else { unknown = [ClaudeSessionWork.unfollowed] }
            }
            reportWork()
            heartbeat = Task { [weak self] in
                while !Task.isCancelled, let self { await self.beat(); try? await Task.sleep(nanoseconds: 1_000_000_000) }
            }
        } catch { if !stopping { process.stop(gracefully: false) } }
    }
    func stop(gracefully: Bool) { stopping = true; settle(); process.stop(gracefully: gracefully) }
    private func exited(_ status: Int32, _ errors: String) {
        settle()
        if !stopping { (model?.terminals as? AgentRuns)?.ended(self, id, status: status, output: errors) }
    }
    private func settle() {
        heartbeat?.cancel()
        model?.closeHeadlessRequest(trustKey, session: id)
        let gone = YmuxError.message("Claude Code ended")
        for waiting in requests.values { waiting(.failure(gone)) }
        for waiting in handing.values { waiting(.failure(gone)) }
        requests = [:]; handing = [:]; clearDone?(gone); clearDone = nil
    }

    // MARK: Folder trust

    /// It starts in any folder, but leaves out what the project's settings allow until the user trusts the folder.
    /// Its terminal asks that first; here it says so and goes on, and so does the card.
    private var trustKey: String { "claude:\(id):trust" }
    private func askForTrust(_ errors: String) {
        guard untrusted == nil, !stopping, let model, let trust = ClaudeFolderTrust(errors) else { return }
        untrusted = trust
        guard model.state.settings.declinedFolderTrust?.contains(trust.folder) != true else { return }
        model.showHeadlessRequest(Attention(id: trustKey, wireID: "trust", method: Attention.folderTrust, params: trust.params, sessionID: id, generation: 0), asks: "Trust \(trust.folder)?")
    }
    func answer(_ request: Attention, _ response: Object) async throws {
        guard let model, let trust = untrusted, request.method == Attention.folderTrust else { throw YmuxError.message("This request is no longer open.") }
        switch string(response["decision"]) {
        case "trust":
            try await Task.detached { try FolderTrust.trustForClaude(trust.folder, file: trust.file) }.value
            restarts = true
        case "continue": model.state.settings.declinedFolderTrust = (model.state.settings.declinedFolderTrust ?? []) + [trust.folder]
        default: throw YmuxError.message("Unknown answer")
        }
        model.closeHeadlessRequest(request.id, session: id)
        try? model.persist("claude.folder_trust")
        if restarts { wake() }
    }
    /// Claude Code reads the project's settings when it starts.
    private func restart() {
        restarts = false
        Task { [id, weak model] in try? await model?.restartTerminalAgent(id) }
    }

    // MARK: Talking to ymux

    @discardableResult private func tell(_ operation: String, _ body: Object) async throws -> Object {
        guard let model, !stopping else { throw YmuxError.message("This connection is over") }
        return try await model.terminalCLIRequest(id, operation: operation, body: body.merging(["binding": binding]) { $1 })
    }
    private func report(_ operation: String, _ body: Object) {
        let body = UncheckedObject(body), before = reports
        reports = Task { [weak self] in await before?.value; _ = try? await self?.tell(operation, body.value) }
    }
    func wake() { Task { await beat() } }
    private func beat() async {
        guard !beating else { return }
        beating = true; defer { beating = false }
        var body: Object = ["threadId": threadID, "idle": isIdle, "output": answer]
        if let turn { body["turnId"] = turn } else { body["row"] = row; body["permissionMode"] = mode; body["permissionModeThread"] = threadID; body["permissionModeAge"] = 0 }
        if let inputAck { body["inputAck"] = inputAck }
        guard let value = try? await tell("poll", body) else { return }
        if restarts, isIdle, tasks.isEmpty, object(value["command"]).isEmpty { restart(); return }
        await configure(object(value["configuration"]))
        let command = object(value["command"]), key = string(command["id"])
        guard !key.isEmpty, key != lastCommand else { return }
        lastCommand = key
        // A prompt is answered once Claude Code took it, and heartbeats go on meanwhile.
        Task { [weak self] in
            guard let self else { return }
            var reply: Object = ["id": key]
            do { reply["result"] = try await self.carryOut(command) } catch { reply["error"] = error.localizedDescription }
            _ = try? await self.tell("ack", reply)
        }
    }
    private var isIdle: Bool { turn == nil && handing.isEmpty && clearing == nil && !compacting }

    private func carryOut(_ command: Object) async throws -> Object {
        switch string(command["operation"]) {
        case "prompt":
            guard isIdle else { throw YmuxError.message("Claude is busy; prompt was not submitted") }
            let context = string(command["promptContext"])
            let text = (command["human"] as? Bool == true ? "The user submitted through ymux:\n" : "") + string(command["text"])
                + (context.isEmpty ? "" : "\n\n<ymux-application-context>\n" + context + "\n</ymux-application-context>")
            return ["turn": ["id": try await hand(text)]]
        case "verbatim":
            let text = string(command["text"])
            if text.trimmingCharacters(in: .whitespacesAndNewlines) == "/clear" { try await clear(); return [:] }
            let steers = turn != nil, taken = try await hand(text)
            return steers ? ["steered": true] : ["turn": ["id": taken]]
        case "clear":
            guard isIdle else { throw YmuxError.message("Claude is busy; the conversation was not cleared") }
            try await clear(); return [:]
        case "interrupt":
            guard turn != nil else { return [:] }
            interrupting = true
            return try await control(["subtype": "interrupt"], timeout: 20)
        case "snapshot": return ["path": try await saveTranscript()]
        case "quiesce":
            return ["idle": isIdle, "draft": "", "queued": 0, "compacting": compacting, "surfaces": ["terminal"], "runningTools": tools.count,
                    "tasks": tasks.map(\.title), "schedules": schedules.map(\.object), "unknown": unknown, "permissionMode": mode]
        case "release": return [:]
        default: throw YmuxError.message("Claude Code can't do this without its terminal")
        }
    }
    /// The model and effort chosen in ymux, before the next turn.
    private func configure(_ wanted: Object) async {
        let model = string(wanted["model"]), effort = string(wanted["effort"])
        guard turn == nil, !model.isEmpty, (model, effort) != applied else { return }
        if model != applied.model { guard (try? await control(["subtype": "set_model", "model": model])) != nil else { return } }
        if effort != applied.effort, !effort.isEmpty { _ = try? await control(["subtype": "apply_flag_settings", "settings": ["effortLevel": effort]]) }
        applied = (model, effort)
    }
    private func reportWork() {
        report("background", ["threadId": threadID, "tasks": tasks.map(\.title), "taskIds": tasks.map(\.id), "schedules": schedules.map(\.object), "unknown": unknown])
    }
    /// `Stop`: the complete list of what will wake this conversation later.
    private func stopped(_ input: Object) {
        if let jobs = input["session_crons"] as? [Object] {
            schedules = jobs.compactMap { job in
                let once = job["recurring"] as? Bool == false, prompt = string(job["prompt"])
                return ClaudeSchedule(["id": once && wakeupPrompts.contains(prompt) ? ClaudeSchedule.wakeupID : string(job["id"]), "recurring": !once, "prompt": prompt, "nextFireAt": job["next_fire_at"] ?? NSNull()])
            }
            unknown = []
        } else { unknown = [ClaudeSessionWork.unfollowed] }
        if let now = input["permission_mode"] as? String { mode = now }
        reportWork()
    }
    /// The conversation's last message in its history file.
    private func lastRow() async -> String {
        guard let model, let session = model.view.session(id), let url = Coordinator.claudeTranscriptURL(threadID: threadID, workspace: session.workspace, projects: model.claudeProjectsDirectory) else { return "" }
        return await Task.detached { SessionFeed.lastClaudeRow(url) }.value
    }

    // MARK: Talking to Claude Code

    func contextSummary() async throws -> Object {
        try await control(["subtype": "get_context_usage", "detail": "summary"], timeout: 6)
    }
    private func control(_ request: Object, timeout: TimeInterval = 30) async throws -> Object {
        let key = UUID().uuidString
        let answer: UncheckedObject = try await withCheckedThrowingContinuation { waiting in
            requests[key] = { waiting.resume(with: $0) }
            process.send(["type": "control_request", "request_id": key, "request": request])
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9))
                self?.requests.removeValue(forKey: key)?(.failure(YmuxError.message("Claude Code didn't answer \(string(request["subtype"])) in time")))
            }
        }
        return answer.value
    }
    private func answer(_ request: String, _ response: Object) {
        process.send(["type": "control_response", "response": ["subtype": "success", "request_id": request, "response": response] as Object])
    }
    @discardableResult private func write(_ text: String, more: Object = [:]) -> String {
        model?.ledger(id).interrupt()
        if turn == nil { pendingContext = text.contains("<ymux-application-context>") ? text : nil }
        else { model?.ledger(id).injection(text) }
        let key = UUID().uuidString.lowercased()
        process.send(["type": "user", "message": ["role": "user", "content": text], "parent_tool_use_id": NSNull(), "session_id": threadID, "uuid": key].merging(more) { $1 })
        return key
    }
    /// Gives it a message. Returns, once Claude Code has it, the turn it's in.
    private func hand(_ text: String) async throws -> String {
        try await withCheckedThrowingContinuation { waiting in
            let key = write(text)
            handing[key] = { waiting.resume(with: $0) }
            let shown = SessionFeed.userText(text)
            if !shown.isEmpty {
                let item = AgentFeedItem(id: key, kind: .user, text: shown, timestampKnown: true)
                handed.append(item)
                if handed.count > 16 { handed.removeFirst() }
                model?.feed(id) { $0.upsert(item); $0.activeStatus = "Thinking…" }
            }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                self?.handing.removeValue(forKey: key)?(.failure(YmuxError.message("Claude Code didn't take the message in time")))
            }
        }
    }
    private func clear() async throws {
        try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, Error>) in
            clearDone = { error in if let error { waiting.resume(throwing: error) } else { waiting.resume() } }
            clearing = write("/clear")
        }
    }

    // MARK: What it says

    private func received(_ m: Object) {
        if let old = clearedThread, let now = m["session_id"] as? String, now != old {
            clearedThread = nil; threadID = now; row = ""
            report("event", ["kind": "ended", "reason": "clear", "threadId": old, "nextThreadId": now])
            Task { [weak self] in
                await self?.reports?.value
                guard let self, let model = self.model else { return }
                if model.sessionFeeds[self.id] != nil { await model.reloadSessionFeed(self.id) }
            }
        }
        switch string(m["type"]) {
        case "control_response":
            let response = object(m["response"])
            let result: Result<UncheckedObject, Error> = string(response["subtype"]) == "success" ? .success(UncheckedObject(object(response["response"]))) : .failure(YmuxError.message(string(response["error"])))
            requests.removeValue(forKey: string(response["request_id"]))?(result)
        case "control_request": asked(string(m["request_id"]), object(m["request"]))
        case "control_cancel_request": report("attention-resolved", ["dialogId": string(m["request_id"])])
        case "command_lifecycle":
            let key = string(m["command_uuid"]), state = string(m["state"])
            if key == clearing { return }
            // Taken into the running turn, or the start of its own.
            if state == "queued", turn != nil { handing.removeValue(forKey: key)?(.success(turn!)) }
            if state == "started" { if turn == nil { begin(row: key) }; handing.removeValue(forKey: key)?(.success(turn!)) }
        case "conversation_reset": handed.removeAll(); model?.ledger(id).resetSegment(); clearedThread = threadID
        case "system": system(m)
        case "stream_event": streamed(m)
        case "assistant", "user": message(m)
        case "result":
            if clearing != nil { clearing = nil; clearDone?(nil); clearDone = nil } else { end(m) }
        default: break
        }
    }
    private func system(_ m: Object) {
        switch string(m["subtype"]) {
        case "init":
            mode = string(m["permissionMode"])
            // A turn nobody handed it: a finished background task, or its own schedule.
            if turn == nil, clearing == nil { begin(row: "", starter: taskEnded ? "task-notification" : "scheduled-trigger") }
        case "status":
            if let changed = m["permissionMode"] as? String { mode = changed }
            let now = string(m["status"]) == "compacting"
            if now != compacting { compacting = now; model?.feed(id) { $0.activeStatus = now ? "Compacting the conversation…" : nil } }
        case "background_tasks_changed":
            tasks = (m["tasks"] as? [Object] ?? []).map { (string($0["task_id"]), string($0["description"])) }
            reportWork()
        case "task_notification": if turn == nil { taskEnded = true }
        case "compact_boundary": model?.ledger(id).resetSegment(); show(m)
        case "hook_response": model?.ledger(id).interrupt()
        default: break
        }
    }
    private func streamed(_ m: Object) {
        guard string(m["parent_tool_use_id"]).isEmpty else { return }
        let event = object(m["event"]), delta = object(event["delta"])
        switch string(event["type"]) {
        case "message_start":
            let msg = object(event["message"])
            usageStart = (string(msg["id"]), object(msg["usage"]), m["ttft_ms"] as? Int ?? event["ttft_ms"] as? Int, msg["model"] as? String)
            return
        case "message_delta":
            guard let model, let turn else { return }
            let key = m["api_message_id"] as? String ?? usageStart?.id ?? ""
            let first = usageStart?.id == key ? usageStart : nil
            let final = object(event["usage"])
            guard final["output_tokens"] != nil,
                  var call = InspectionCall(claude: (first?.usage ?? [:]).merging(final) { $1 }, id: key,
                                            turn: turn, stop: delta["stop_reason"] as? String, ttft: first?.ttft) else { return }
            call.model = first?.model
            model.recordCall(call, for: id)
            return
        case "content_block_delta": break
        default: return
        }
        let key = "\(string(m["api_message_id"]))#\(event["index"] as? Int ?? 0)"
        if let text = delta["text"] as? String { answer += text; model?.feed(id) { $0.stream(text, id: key, kind: .assistant) } }
        if let text = delta["thinking"] as? String { model?.feed(id) { $0.stream(text, id: key, kind: .thought) } }
    }
    private func message(_ m: Object) {
        show(m)
        guard string(m["parent_tool_use_id"]).isEmpty else { return }
        row = string(m["uuid"])
        let body = object(m["message"]), blocks = body["content"] as? [Object] ?? []
        if string(m["type"]) == "assistant" {
            usedModel = string(body["model"])
            for block in blocks where string(block["type"]) == "tool_use" {
                let callID = string(block["id"])
                tools.insert(callID); answer = ""
                if !callID.isEmpty, toolNames.count < 400 { toolNames[callID] = SessionFeed.claudeToolName(string(block["name"])) }
                // Not in the lists until this turn's Stop, which an interrupted turn doesn't have.
                if ["CronCreate", "CronDelete", "ScheduleWakeup"].contains(string(block["name"])), unknown.isEmpty { unknown = ["schedules changed"]; reportWork() }
                if string(block["name"]) == "ScheduleWakeup" { wakeupPrompts.insert(string(object(block["input"])["prompt"])) }
            }
        } else {
            let ended = blocks.filter { string($0["type"]) == "tool_result" }.map { string($0["tool_use_id"]) }
            if ended.isEmpty || blocks.contains(where: { string($0["type"]) == "text" }) {
                model?.ledger(id).interrupt()
                if turn != nil, !string(m["uuid"]).isEmpty, handing[string(m["uuid"])] == nil {
                    model?.ledger(id).injection(SessionFeed.resultText(body["content"]))
                }
            } else {
                for tool in ended {
                    let name = model?.sessionFeeds[id]?.items.last(where: { $0.id == tool })?.text
                        ?? toolNames.removeValue(forKey: tool)
                        ?? "Tool"
                    model?.ledger(id).tool(tool, name)
                }
            }
            tools.subtract(ended)
            for tool in ended { toolNames.removeValue(forKey: tool) }
            if !ended.isEmpty, let turn { Task { await deliverMail(turn) } }
        }
    }
    private func show(_ m: Object) { let m = UncheckedObject(m); model?.feed(id) { $0.addClaudeRow(m.value) } }
    /// Messages for a working agent go in between its steps.
    private func deliverMail(_ turn: String) async {
        guard let value = try? await tell("next-step-mail", ["threadId": threadID, "turnId": turn]) else { return }
        let text = string(value["text"])
        guard !text.isEmpty else { return }
        let user = value["inputID"] != nil
        if user { guard inputAck != string(value["inputID"]) else { return }; inputAck = string(value["inputID"]) }
        write(text, more: user ? [:] : ["origin": ["kind": "peer", "from": "ymux", "name": "ymux"], "isSynthetic": true])
    }

    // MARK: Turns

    private func begin(row: String, starter: String? = nil) {
        let key = UUID().uuidString
        model?.ledger(id).begin(key)
        if let pendingContext { model?.ledger(id).injection(pendingContext); self.pendingContext = nil }
        turn = key; interrupting = false; answer = ""; taskEnded = false
        report("event", ["kind": "started", "turnId": key, "threadId": threadID, "row": row, "pending": 0, "startedBy": starter ?? ""])
        model?.feed(id) { $0.beginTurn() }
    }
    private func end(_ m: Object) {
        guard let ended = turn else { return }
        turn = nil; tools = []; toolNames = [:]
        let failed = m["is_error"] as? Bool == true
        report("event", ["kind": "completed", "turnId": ended, "threadId": threadID, "answer": string(m["result"]).isEmpty ? answer : string(m["result"]),
                         "model": usedModel, "reason": failed ? "error" : string(m["stop_reason"]), "aborted": interrupting])
        interrupting = false; answer = ""
        model?.finishCalls(id, durationMs: m["duration_ms"] as? Int)
        model?.feed(id) { $0.settle() }
        wake()
    }

    // MARK: What it asks

    private func asked(_ key: String, _ request: Object) {
        switch string(request["subtype"]) {
        case "can_use_tool": Task { await approve(key, UncheckedObject(request)) }
        case "hook_callback": stopped(object(request["input"])); answer(key, [:])
        case "mcp_message":
            let message = UncheckedObject(object(request["message"]))
            Task {
                let reply = (try? await model?.agyMCPRequest(sessionID: id, body: message.value)) ?? nil
                answer(key, ["mcp_response": reply ?? ["jsonrpc": "2.0", "id": 0, "result": Object()]])
            }
        default: process.send(["type": "control_response", "response": ["subtype": "error", "request_id": key, "error": "ymux doesn't answer this"] as Object])
        }
    }
    /// An approval or a question: shown in ymux as any other, for as long as it takes.
    private func approve(_ key: String, _ boxed: UncheckedObject) async {
        let request = boxed.value, input = object(request["input"]), call = string(request["tool_use_id"])
        let suggestions = request["permission_suggestions"] as? [Object] ?? []
        var fields: Object = ["dialogId": key, "threadId": threadID, "tool": string(request["tool_name"]), "input": input, "suggestions": suggestions, "answerable": true, "hold": true]
        if let reason = request["decision_reason"] as? String { fields["reason"] = reason }
        if let agent = request["agent_id"] as? String { fields["agentId"] = agent }
        while !stopping {
            guard let value = try? await tell("dialog", fields) else { try? await Task.sleep(nanoseconds: 500_000_000); continue }
            if value["closed"] as? Bool == true { return }
            guard let chosen = value["answer"] as? Object else { continue }
            if let answers = chosen["answers"] { answer(key, ["behavior": "allow", "updatedInput": input.merging(["answers": answers]) { $1 }, "toolUseID": call]); return }
            model?.feed(id) { feed in
                if let i = feed.items.lastIndex(where: { $0.id == call }) {
                    feed.items[i].decision = FeedDecision(string(chosen["decision"]), source: "User", reason: request["decision_reason"] as? String)
                }
            }
            switch string(chosen["decision"]) {
            case "allow_once": answer(key, ["behavior": "allow", "updatedInput": input, "toolUseID": call])
            case "allow_similar": answer(key, ["behavior": "allow", "updatedInput": input, "updatedPermissions": suggestions, "toolUseID": call])
            default: answer(key, ["behavior": "deny", "message": "The user denied this in ymux.", "toolUseID": call])
            }
            return
        }
    }

    /// The conversation as ymux keeps it for a change of provider, from Claude Code's own history file.
    private func saveTranscript() async throws -> String {
        guard let model, let session = model.view.session(id),
              let url = Coordinator.claudeTranscriptURL(threadID: threadID, workspace: session.workspace, projects: model.claudeProjectsDirectory) else { throw YmuxError.message("Claude Code hasn't saved this conversation") }
        let path = model.directory.appendingPathComponent("claude/\(id)/transcript.json")
        try await Task.detached { [threadID] in try Self.writeTranscript(url, threadID: threadID, to: path) }.value
        return path.path
    }

    /// Stream the export to a sibling file so a failed read or write keeps the last snapshot intact.
    nonisolated static func writeTranscript(_ url: URL, threadID: String, to path: URL) throws {
        var rows = try TranscriptRows(url, claude: true)
        let folder = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = folder.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw YmuxError.message("Couldn't create the Claude Code transcript")
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = try FileHandle(forWritingTo: temp)
        let thread = try JSONEncoder().encode(threadID)
        try file.write(contentsOf: Data(#"{"threadId":"#.utf8) + thread + Data(#","messages":["#.utf8))
        var first = true
        while let row = try rows.next() {
            let message = object(row["message"]), blocks = message["content"] as? [Object] ?? []
            guard ["user", "assistant"].contains(string(row["type"])) else { continue }
            let text = message["content"] as? String ?? blocks.map { string($0["text"]) }.joined()
            let uses: [Object] = blocks.filter { string($0["type"]) == "tool_use" }.map { ["tool": string($0["name"]), "tool_use_id": string($0["id"]), "input": object($0["input"])] }
            let results: [Object] = blocks.filter { string($0["type"]) == "tool_result" }.map { ["tool_use_id": string($0["tool_use_id"]), "text": SessionFeed.resultText($0["content"]), "isError": $0["is_error"] as? Bool ?? false] }
            let entry: Object = ["role": string(row["type"]), "text": text, "toolUses": uses, "toolResults": results]
            if !first { try file.write(contentsOf: Data(",".utf8)) }
            try file.write(contentsOf: JSONSerialization.data(withJSONObject: entry))
            first = false
        }
        try file.write(contentsOf: Data("]}".utf8))
        try file.close()
        guard rename(temp.path, path.path) == 0 else { throw YmuxError.message("Couldn't save the Claude Code transcript") }
    }
}
