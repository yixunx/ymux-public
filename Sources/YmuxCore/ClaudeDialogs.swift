import Foundation

/// Claude Code's approvals and questions, shown and answered in ymux while its terminal shows its own dialog.
///
/// ymux's plugin reports each dialog with the `dialog` operation, and one it can answer waits in that request
/// (`hold`) until the user answers here, the terminal is answered first (`attention-resolved`) or the wait is over
/// and it asks again. Whoever answers first counts. Where the plugin can't answer (a managed plugin sends
/// `PermissionRequest` past it, #272), the card shows what's asked and leads to the terminal.
extension Coordinator {
    /// What the plugin last said about an open dialog, and the user's answer until the plugin takes it. Transient.
    struct ClaudeDialog {
        var fields: Object
        var answer: Object?
        /// When a request last waited here for the answer.
        var heldAt = Date.distantPast
        /// A subagent asks; it can go on after the turn.
        var isSubagents: Bool { !string(fields["agentId"]).isEmpty }
    }
    private static let claudeDialogFields = ["tool", "input", "suggestions", "reason", "agentId", "answerable"]
    private static func claudeDialogPrefix(_ id: String) -> String { "claude:\(id):" }

    func claudeDialog(_ session: Session, body: Object) async throws -> Object {
        let id = session.id, dialogID = string(body["dialogId"]), key = Self.claudeDialogPrefix(id) + dialogID
        guard session.provider == .claude, !dialogID.isEmpty else { throw YmuxError.message("This dialog has no identity") }
        if claudeClosedDialogs.contains(key) {
            // It asks again although the answer was given to it: that response never arrived.
            if body["hold"] as? Bool == true, let answer = claudeTakenAnswers[key]?.answer { return ["answer": answer] }
            // A request sent before the dialog closed can arrive after it did.
            return ["closed": true]
        }
        let sent = body.filter { Self.claudeDialogFields.contains($0.key) && !($0.value is NSNull) }
        if !sent.isEmpty { showClaudeDialog(session, key: key, fields: sent) }
        // ymux forgot it, for example at the turn's end while a subagent still asks: the plugin sends it again.
        guard claudeDialogs[key] != nil else { return ["unknown": true] }
        guard body["hold"] as? Bool == true else { return [:] }
        let deadline = Date().addingTimeInterval(claudeDialogWait)
        while true {
            guard let dialog = claudeDialogs[key] else {
                guard claudeClosedDialogs.contains(key) else { return ["unknown": true] }
                // An earlier request, which Claude Code had given up on, may have taken it meanwhile.
                return claudeTakenAnswers[key]?.answer.map { ["answer": $0] } ?? ["closed": true]
            }
            if let answer = dialog.answer { closeClaudeDialog(id, key: key); claudeTakenAnswers[key] = dialog; return ["answer": answer] }
            guard Date() < deadline else { return [:] }
            claudeDialogs[key]?.heldAt = Date()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    private func showClaudeDialog(_ session: Session, key: String, fields: Object) {
        let known = claudeDialogs[key]
        let merged = (known?.fields ?? [:]).merging(fields) { $1 }
        claudeDialogs[key, default: ClaudeDialog(fields: merged)].fields = merged
        let params = ClaudeDialogCard.params(merged, workspace: session.workspace)
        let method = string(merged["tool"]) == "AskUserQuestion" ? "claude/requestUserInput" : "claude/requestApproval"
        if let i = attention.firstIndex(where: { $0.id == key }) {
            if jsonText(attention[i].params) != jsonText(params) { attention[i].params = params }
        } else {
            attention.append(Attention(id: key, wireID: key, method: method, params: params, sessionID: session.id, generation: 0))
            let subject = [string(params["toolTitle"]), string(params["command"])].filter { !$0.isEmpty }.joined(separator: ": ")
            enqueueUpdate(from: session.id, kind: "Needs human input", detail: (method.hasSuffix("Input") ? "Asked the user: " + ClaudeDialogCard.questionText(merged) : "Approval requested: " + subject))
            saveUI()
        }
    }
    /// The dialog is over, answered here or in the terminal.
    func closeClaudeDialog(_ id: String, key: String) {
        claudeClosedDialogs.insert(key)
        claudeDialogs[key] = nil; claudeTakenAnswers[key] = nil
        guard attention.contains(where: { $0.id == key }) else { return }
        attention.removeAll { $0.id == key }
        settleHumanInputUpdate(id)
        saveUI()
    }
    func closeClaudeDialog(_ id: String, dialogID: String) { closeClaudeDialog(id, key: Self.claudeDialogPrefix(id) + dialogID) }
    /// The turn is over, and so is what its main loop asked. A background subagent's dialog stays open.
    func endClaudeTurnRequests(_ id: String) {
        let prefix = Self.claudeDialogPrefix(id)
        let kept = Set(claudeDialogs.filter { $0.key.hasPrefix(prefix) && $0.value.isSubagents }.keys)
        for key in claudeDialogs.keys where key.hasPrefix(prefix) && !kept.contains(key) { claudeDialogs[key] = nil; claudeClosedDialogs.insert(key) }
        claudeTakenAnswers = claudeTakenAnswers.filter { !$0.key.hasPrefix(prefix) || $0.value.isSubagents }
        // These end when Pi, or the user, says so.
        attention.removeAll { $0.sessionID == id && !kept.contains($0.id) && ![Attention.piDialog, Attention.folderTrust].contains($0.method) }
    }
    /// The process that asked is gone, or its plugin started anew: nobody waits for an answer any more.
    func forgetClaudeDialogs(_ id: String) {
        let prefix = Self.claudeDialogPrefix(id)
        for key in claudeDialogs.keys where key.hasPrefix(prefix) { claudeDialogs[key] = nil }
        claudeClosedDialogs = claudeClosedDialogs.filter { !$0.hasPrefix(prefix) }
        claudeTakenAnswers = claudeTakenAnswers.filter { !$0.key.hasPrefix(prefix) }
        // The trust card comes before `ready` and goes with its process (`HeadlessClaude`).
        func isOver(_ request: Attention) -> Bool { request.sessionID == id && request.method.hasPrefix("claude/") && request.method != Attention.folderTrust }
        guard attention.contains(where: isOver) else { return }
        attention.removeAll(where: isOver)
        settleHumanInputUpdate(id)
    }
    /// Drops the lead's undelivered "Needs human input" once nothing in the session waits for the user.
    func settleHumanInputUpdate(_ id: String) {
        guard !isHeldUp(id) else { return }
        state.supervisorUpdates?.removeAll { $0.sourceID == id && $0.kind == "Needs human input" && $0.delivery == "pending" }
    }

    /// Gives the user's answer to the plugin's waiting request, and returns once it took it.
    func answerClaudeDialog(_ request: Attention, response: Object) async throws {
        let key = request.id
        guard attention.contains(where: { $0.id == key }) else { throw YmuxError.message("This request is no longer open.") }
        guard request.isAnsweredInCard, let dialog = claudeDialogs[key] else { throw YmuxError.message("Answer in the agent's terminal") }
        guard dialog.answer == nil else { throw YmuxError.message("Your answer is already on its way.") }
        claudeDialogs[key]?.answer = try ClaudeDialogCard.answer(response, to: dialog.fields)
        let deadline = Date().addingTimeInterval(claudeAnswerWait)
        while Date() < deadline {
            guard claudeDialogs[key]?.answer != nil else { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard claudeDialogs[key]?.answer != nil else { return }
        // Not taken later, when the user may have answered in the terminal.
        claudeDialogs[key]?.answer = nil
        if Date().timeIntervalSince(claudeDialogs[key]?.heldAt ?? .distantPast) > claudeAnswerWait, let session = state.sessions.first(where: { $0.id == request.sessionID }) {
            showClaudeDialog(session, key: key, fields: ["answerable": false])
        }
        throw YmuxError.message("Claude Code didn't take the answer. Answer in its terminal.")
    }
}

/// Turns what Claude Code asks into a card's params and the user's choice into the plugin's answer.
enum ClaudeDialogCard {
    static func params(_ fields: Object, workspace: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Object {
        let tool = string(fields["tool"]), input = object(fields["input"])
        var params: Object = ["tool": tool]
        if fields["answerable"] as? Bool != true { params["inTerminal"] = true }
        func set(_ key: String, _ value: String?, limit: Int = 4000) { if let value, !value.isEmpty { params[key] = AgentRequestCard.clip(value, limit) } }
        func name(_ path: String) -> String { (path as NSString).lastPathComponent }
        func edit(_ path: String, _ kind: String, _ diff: String) {
            params["changes"] = [["path": path, "kind": kind, "diff": AgentRequestCard.clip(diff, AgentRequestCard.diffLimit)] as Object]
            params["toolTitle"] = "\(["add": "Create", "replace": "Overwrite"][kind] ?? "Edit") \(name(path))"; params["toolKind"] = "edit"
        }
        func change(_ row: Object) -> String {
            let everywhere = row["replace_all"] as? Bool == true ? "@@ every match in the file @@" : ""
            return [everywhere, AgentRequestCard.prefixed(string(row["old_string"]), "-"), AgentRequestCard.prefixed(string(row["new_string"]), "+")].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        set("reason", fields["reason"] as? String, limit: 1000)
        switch tool {
        case "AskUserQuestion":
            let questions = input["questions"] as? [Object] ?? []
            params["toolTitle"] = questions.count > 1 ? "\(questions.count) questions" : "Question"; params["toolKind"] = "question"
            // Claude Code files the answers under each question's own text.
            params["questions"] = questions.map { $0.merging(["id": string($0["question"])]) { $1 } }
            return params
        case "Bash", "PowerShell":
            let about = string(input["description"])
            params["toolTitle"] = about.isEmpty ? "Run command" : about; params["toolKind"] = "execute"
            set("command", input["command"] as? String, limit: 8000)
            if input["dangerouslyDisableSandbox"] as? Bool == true { params["bypassSandbox"] = true }
        case "Edit": edit(string(input["file_path"]), "update", change(input))
        case "MultiEdit": edit(string(input["file_path"]), "update", (input["edits"] as? [Object] ?? []).map(change).joined(separator: "\n"))
        case "Write":
            let path = string(input["file_path"])
            edit(path, exists(path) ? "replace" : "add", AgentRequestCard.prefixed(string(input["content"]), "+"))
        case "NotebookEdit":
            let cell = string(input["cell_id"]).isEmpty ? "" : " " + string(input["cell_id"])
            let what = ["insert": "a new cell" + (cell.isEmpty ? "" : " after" + cell), "delete": "deletes the cell" + cell][string(input["edit_mode"])] ?? "replaces the cell" + cell
            edit(string(input["notebook_path"]), "update", ["@@ \(what) @@", AgentRequestCard.prefixed(string(input["new_source"]), "+")].filter { !$0.isEmpty }.joined(separator: "\n"))
        case "Read":
            params["toolTitle"] = "Read \(name(string(input["file_path"])))"; params["toolKind"] = "read"; set("path", input["file_path"] as? String)
        case "WebFetch":
            params["toolTitle"] = "Open a web page"; params["toolKind"] = "network"; set("target", input["url"] as? String)
        case "WebSearch":
            params["toolTitle"] = "Search the web"; params["toolKind"] = "network"; set("target", input["query"] as? String)
        case "ExitPlanMode":
            params["toolTitle"] = "Start on this plan"; params["toolKind"] = "plan"; set("detail", input["plan"] as? String, limit: 12_000)
        default:
            let parts = tool.components(separatedBy: "__")
            if parts.count >= 3, parts[0] == "mcp" {
                params["toolTitle"] = "Use an MCP tool"; params["toolKind"] = "mcp"; params["mcpServer"] = parts[1]; params["mcpTool"] = parts[2...].joined(separator: "__")
            } else { params["toolTitle"] = tool.isEmpty ? "Use a tool" : "Use \(tool)" }
            set("detail", AgentRequestCard.fields(input))
        }
        var options: [Object] = [["id": "allow_once", "label": tool == "ExitPlanMode" ? "Approve plan" : "Allow once", "style": "primary"]]
        if let similar = similar(fields["suggestions"] as? [Object] ?? [], workspace: workspace) { options.append(similar) }
        options.append(["id": "deny", "label": tool == "ExitPlanMode" ? "Keep planning" : "Deny", "style": "destructive"])
        params["options"] = options
        return params
    }
    /// The option for what Claude Code offers to remember ("don't ask again"). nil when ymux can't say what it would allow.
    private static func similar(_ updates: [Object], workspace: String) -> Object? {
        guard !updates.isEmpty else { return nil }
        var notes: [String] = [], onlySession = true
        for update in updates {
            let session = ["session", "cliArg"].contains(string(update["destination"]))
            let place = session ? "in this session" : string(update["destination"]) == "userSettings" ? "in every project" : "in this project"
            onlySession = onlySession && session
            switch string(update["type"]) {
            case "addRules":
                let rules = (update["rules"] as? [Object] ?? []).map { rule in string(rule["ruleContent"]).isEmpty ? string(rule["toolName"]) : "\(string(rule["toolName"]))(\(string(rule["ruleContent"])))" }
                guard string(update["behavior"]) == "allow", !rules.isEmpty else { return nil }
                notes.append("allows " + rules.map { "`\($0)`" }.joined(separator: ", ") + " " + place)
            case "setMode":
                guard string(update["mode"]) == "acceptEdits" else { return nil }
                notes.append("turns on accept edits mode " + place)
            case "addDirectories":
                let folders = (update["directories"] as? [String] ?? []).filter { $0 != workspace }
                if !folders.isEmpty { notes.append("adds " + folders.map { "`\($0)`" }.joined(separator: ", ") + " to the working folders " + place) }
            default: return nil
            }
        }
        guard !notes.isEmpty else { return nil }
        let note = notes.joined(separator: "; ")
        return ["id": "allow_similar", "label": onlySession ? "Allow for session" : "Always allow", "style": "secondary", "note": note.prefix(1).uppercased() + note.dropFirst() + "."]
    }
    static func questionText(_ fields: Object) -> String {
        (object(fields["input"])["questions"] as? [Object] ?? []).map { string($0["question"]) }.joined(separator: " / ")
    }

    /// `{"decision": <option>}`, or `{"answers": {<question ID>: {"answers": [...]}}}` as Codex's questions take it.
    static func answer(_ response: Object, to fields: Object) throws -> Object {
        if string(fields["tool"]) == "AskUserQuestion" {
            let given = object(response["answers"])
            var answers: Object = [:]
            for question in object(fields["input"])["questions"] as? [Object] ?? [] {
                let text = string(question["question"]), chosen = object(given[text])["answers"] as? [String] ?? []
                guard !chosen.isEmpty else { throw YmuxError.message("Answer every question first") }
                answers[text] = chosen.joined(separator: ", ")
            }
            return ["answers": answers]
        }
        switch string(response["decision"]) {
        case "allow_once", "allow", "accept": return ["decision": "allow_once"]
        case "allow_similar": return ["decision": "allow_similar"]
        case "deny", "decline": return ["decision": "deny"]
        default: throw YmuxError.message("Unknown answer")
        }
    }
}
