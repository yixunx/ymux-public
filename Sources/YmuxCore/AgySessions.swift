import Foundation

/// One connection per TUI, shared by its short-lived hooks and statusLine processes
/// and its persistent MCP server. Only a confirmed conversation UUID survives it.
@MainActor final class AgyConnection {
    var linked = false
    var idle = false
    var failure: String?
    var stop: Object?
    var interrupt = false
    var sawPrompt = false
    var approval = false
    // statusLine only reports a boolean. Pre/PostToolUse delimit candidate
    // calls in this invocation. Don't guess which parallel call is waiting.
    var toolSteps = [Int: String]()
    var approvalDetail: String {
        let steps = toolSteps.sorted { $0.key < $1.key }
        guard let first = steps.first else { return "Tool details unavailable. Check the Antigravity terminal." }
        if steps.count == 1 { return first.value }
        return "Pending tools · " + steps.prefix(3).map(\.value).joined(separator: ", ") + (steps.count > 3 ? " …" : "")
    }
    var pendingPaste: String?
    var pendingContext: String?
    var pendingParts: String?
    var reportedModel: ModelChoice?
    var pendingSteer: String?
    var tokens: Int?
    let tools: [Object]
    init(tools: [Object]) { self.tools = tools }
}

enum AgyInput {
    /// Only the active grid. The last pair of rules surrounds the multi-line editor.
    static func hasDraft(_ screen: String) -> Bool? {
        let parts = screen.replacingOccurrences(of: "─{6,}", with: "\u{0}", options: .regularExpression)
            .components(separatedBy: "\u{0}")
        guard parts.count >= 3 else { return nil }
        let input = parts[parts.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.hasPrefix(">") else { return nil }
        // On resume 1.6.4 paints this dim hint inside the empty editor.
        // Only accept the whole placeholder, never a prefix of a draft.
        let hints = ["> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)",
                     "> Plan mode: research & plan only (shift+tab to cycle)",
                     "> Accept-edits mode: file edits auto-approved (shift+tab to cycle)"]
        let line = input.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if line == ">" || hints.contains(line) { return false }
        // At narrow widths agy reserves the final cell and adds three dots.
        // A different suffix or another line must still block the paste.
        if line.contains(" mode: "), line.hasSuffix("..."), !input.contains("\n"),
           hints.contains(where: { line.count < $0.count && $0.hasPrefix(line.dropLast(3)) }) { return false }
        return true
    }
    static func paste(_ text: String) throws -> String {
        guard !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else {
            throw ClaudeRefused(message: "Antigravity can't paste a prompt containing terminal control characters.")
        }
        return "\u{1b}[200~" + text + "\u{1b}[201~\r"
    }
}

extension Coordinator {
    func agyWorkSummary(_ id: String) -> String {
        guard let connection = agySessions[id] else { return "not connected" }
        var items = [String]()
        if connection.approval { items.append("approval needed") }
        if connection.pendingSteer != nil { items.append("steer pending") }
        if connection.pendingPaste != nil { items.append("paste pending") }
        if (executingTools[id] ?? 0) > 0 || (!connection.approval && !connection.toolSteps.isEmpty) {
            items.append("tool in progress")
        }
        return items.isEmpty ? "none reported" : items.joined(separator: ", ")
    }

    static var agyEagerTools: [String] {
        let groups = [tools, communicationTools, leadTools, localTaskTools, quickChatTools, sideChatTools, handoffTools, probeExtraTools]
        return Set(groups.joined().map { string($0["name"]) }).sorted()
    }

    func prepareAgy(_ session: Session) async throws {
        try validateAgySession(readOnly: session.readOnly)
        let executable = agyExecutable, environment = await loadTerminalEnvironment(), config = agyConfigDirectory
        let tools = Self.dynamicTools(for: session, localTasks: offersLocalTasks)
        // agy loads eager tools globally, but tools/list and dispatch remain role-specific.
        let names = Self.agyEagerTools
        try await Task.detached {
            _ = try AgyCatalog.load(executable: executable, environment: environment)
            try AgyConfiguration.install(in: config, names: names)
        }.value
        guard claudePlugins[session.id] == nil, let transport = claudeTransport else { return }
        let root = directory.appendingPathComponent("agy/\(session.id)/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONSerialization.data(withJSONObject: ["url": transport.endpoint + "/" + session.id,
                                                              "binding": root.lastPathComponent, "token": transport.token])
        try data.write(to: root.appendingPathComponent("connection.json"), options: .atomic)
        claudePlugins[session.id] = root
        agySessions[session.id] = AgyConnection(tools: tools)
    }

    static func agyArguments(executable: String, session: Session, folders: [String] = []) throws -> [String] {
        guard let choice = session.modelChoice, choice.provider == .agy, !session.archived else {
            throw YmuxError.message("Choose an active Antigravity session.")
        }
        guard !session.readOnly else { throw YmuxError.message(AgyCatalog.noReadOnly) }
        var args = [executable, "--no-server"]
        if session.threadID != "agy-new-" + session.id {
            guard UUID(uuidString: session.threadID) != nil else { throw YmuxError.message("Invalid Antigravity conversation ID.") }
            args += ["--conversation", session.threadID]
        }
        var roots = [session.workspace]
        var seen = Set([FolderTrust.canonical(session.workspace)])
        for folder in folders where folder.hasPrefix("/") {
            let path = FolderTrust.canonical(folder)
            var directory: ObjCBool = false
            guard path != "/", seen.insert(path).inserted,
                  FileManager.default.fileExists(atPath: path, isDirectory: &directory), directory.boolValue else { continue }
            roots.append(path)
            args += ["--add-dir", path]
        }
        // This native file permission doesn't expand the shell sandbox.
        // It applies only to this writable TUI. Leave all other agy rules intact.
        let settings: Object = ["statusLine": ["type": "command", "command": AgyConfiguration.status],
                                "trustedWorkspaces": roots, "allowNonWorkspaceAccess": true]
        return args + ["--model", choice.model + (choice.effort.isEmpty ? "" : "-" + choice.effort),
                       "--settings", jsonText(settings)]
    }

    /// The shared command queue owns the timeout and ack. An idle paste runs once,
    /// here on the main actor. A busy turn takes its command at PreInvocation.
    func startAgyCommand(_ id: String, command: Object) throws {
        guard let connection = agySessions[id], let session = view.session(id), let terminals else {
            throw ClaudeRefused(message: "Antigravity isn't connected.")
        }
        if let failure = connection.failure { throw ClaudeRefused(message: failure) }
        switch string(command["operation"]) {
        case "interrupt":
            guard session.activeTurn != nil else { throw ClaudeRefused(message: "Antigravity is already idle.") }
            try terminals.writeAgyInput(id, text: "\u{1b}")
            connection.interrupt = true
        case "prompt", "verbatim":
            let verbatim = string(command["operation"]) == "verbatim"
            if verbatim && string(command["text"]).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") {
                throw ClaudeRefused(message: "Run Antigravity slash commands in the session terminal.")
            }
            if session.activeTurn != nil {
                guard connection.pendingSteer == nil else { throw ClaudeRefused(message: "Antigravity still has a steer waiting. Send again after it takes that message.") }
                guard verbatim || string(command["deliverAs"]) == "steer" else { throw ClaudeRefused(message: "Antigravity is working. Steer it or wait for its turn to end.") }
                connection.pendingSteer = string(command["id"])
                finishInboxWait(id, reason: "New input received")
                return
            }
            guard string(command["deliverAs"]) != "steer" else {
                throw ClaudeRefused(message: "Antigravity is already idle. Send a new message instead.")
            }
            guard connection.idle, connection.pendingPaste == nil, !connection.approval,
                  let draft = AgyInput.hasDraft(terminals.activeScreenText(id) ?? "") else {
                throw ClaudeRefused(message: "Antigravity's prompt box isn't ready. Check the session's terminal before sending again.")
            }
            guard !draft else { throw ClaudeRefused(message: "Antigravity has a draft. Submit or clear it in the session's terminal before sending again.") }
            let prompt = Self.agyPrompt(session, command)
            try terminals.writeAgyInput(id, text: AgyInput.paste(prompt.text))
            connection.pendingPaste = string(command["id"])
            connection.pendingContext = prompt.context
            connection.pendingParts = command["contextParts"] as? String
        default: throw ClaudeRefused(message: "This operation isn't supported for Antigravity sessions.")
        }
    }

    /// Reuse the long role instructions until they change. A manager's inbox
    /// and other-conversation notes are specific to this input, even on a steer.
    static func agyPrompt(_ session: Session, _ command: Object) -> (text: String, context: String?) {
        var text = (command["human"] as? Bool == true ? "The user submitted through ymux:\n" : "") + string(command["text"])
        let context = string(command["context"])
        let changed = !context.isEmpty && session.claudeHeldContext != HeldContext(threadID: session.threadID, digest: contextDigest(context))
        let notes = [changed ? context : "", string(command["promptContext"])].filter { !$0.isEmpty }
        if !notes.isEmpty { text += "\n\n<ymux-application-context>\n" + notes.joined(separator: "\n\n") + "\n</ymux-application-context>" }
        return (text, changed ? context : nil)
    }

    /// Translate agy's callbacks to the same operations as the Claude plugin and Pi extension.
    /// Nested callbacks still pass the per-launch binding check in terminalCLIRequest.
    func agyRequest(_ index: Int, operation: String, body: Object) async throws -> Object {
        var session = state.sessions[index]
        let id = session.id, binding = string(body["binding"])
        guard session.provider == .agy, let connection = agySessions[id] else { throw YmuxError.message("No active Antigravity session.") }
        func send(_ op: String, _ fields: Object = [:]) async throws {
            var request = fields
            request["threadId"] = session.threadID
            request["binding"] = binding
            _ = try await terminalCLIRequest(id, operation: op, body: request)
        }
        if operation == "agy-tools" { return ["tools": connection.tools] }
        let hook = string(body["hookEventName"]), phase = string(body["agent_state"])
        let thread = string(body[operation == "agy-status" ? "conversation_id" : "conversationId"])
        let root = string(body["rootConversationId"])
        if !root.isEmpty, root != thread { return [:] } // A subagent cannot finish or steer its parent.
        let isNew = session.threadID == "agy-new-" + session.id
        if !thread.isEmpty, thread != session.threadID {
            guard isNew, UUID(uuidString: thread) != nil, !state.sessions.contains(where: { $0.threadID == thread }) else {
                connection.failure = "Antigravity opened a different conversation. Check the session's terminal before resuming."
                claudeStartProblems[id] = connection.failure
                throw YmuxError.message(connection.failure!)
            }
            let previous = session
            session.threadID = thread
            state.sessions[index] = session
            do { try persist("agy.conversation") } catch { state.sessions[index] = previous; throw error }
        }
        if operation == "agy-linked" { connection.linked = true }
        if operation == "agy-status" {
            if phase == "idle", thread.isEmpty, !isNew, !claudeReady.contains(id) { return [:] }
            connection.idle = phase == "idle"
            if phase == "error", !claudeReady.contains(id) {
                connection.failure = "Antigravity couldn't start. Check agy models and, if signed out, run agy login in a terminal."
                return [:]
            }
            if !["initializing", "authenticating", "error"].contains(phase) {
                let model = object(body["model"])
                let choice = AgyCatalog.choice(string(model["id"]), effort: model["effort"] as? String)
                if let choice { connection.reportedModel = choice }
                if let choice, !switchingModels.contains(id), choice != session.modelChoice {
                    session.modelChoice = choice; session.revision += 1; session.updatedAt = Date()
                    state.sessions[index] = session
                    try persist("agy.native_configuration_changed")
                }
                let window = object(body["context_window"])
                if let size = window["context_window_size"] as? Int, (1...1_000_000_000).contains(size),
                   let percent = window["used_percentage"] as? Double, (0...100).contains(percent) {
                    connection.tokens = Int((Double(size) * percent / 100).rounded())
                    setContext(index, tokens: connection.tokens)
                }
            }
        }
        if !claudeReady.contains(id), connection.idle, connection.linked {
            try await send("ready", ["features": [Self.verbatimPromptFeature]])
            return [:]
        }
        guard claudeReady.contains(id), connection.failure == nil else { return [:] }
        if hook == "PreToolUse" {
            let name = string(body["tool"])
            if connection.tools.contains(where: { "mcp_ymux_" + string($0["name"]) == name }) {
                return ["decision": "auto_approve"]
            }
            let preview = string(body["preview"])
            if !name.isEmpty {
                connection.toolSteps[body["stepIdx"] as? Int ?? -1] = preview.isEmpty ? name : "\(preview) · \(name)"
            }
            return [:]
        }
        if hook == "PostToolUse" {
            connection.toolSteps[body["stepIdx"] as? Int ?? -1] = nil
            return [:]
        }
        if hook == "PreInvocation" || hook == "Stop" || phase == "idle" || phase == "error" {
            connection.toolSteps.removeAll()
        }
        if hook == "Stop" {
            if body["fullyIdle"] as? Bool != false { connection.stop = body }
            return [:]
        }
        let starts = ["working", "tool_use", "reviewing"].contains(phase) || ["PreInvocation", "SessionStart"].contains(hook)
        if starts, !thread.isEmpty {
            let turn = session.activeTurn ?? UUID().uuidString
            if session.activeTurn == nil {
                connection.stop = nil
                connection.idle = false
                connection.sawPrompt = connection.pendingPaste != nil
                try await send("event", ["kind": "started", "turnId": turn])
            }
            if let key = connection.pendingPaste {
                connection.pendingPaste = nil
                if let text = connection.pendingContext {
                    connection.pendingContext = nil
                    var fields: Object = ["text": text, "turnId": turn, "receipt": key]
                    fields["contextParts"] = connection.pendingParts
                    try await send("context", fields)
                }
                try await send("ack", ["id": key, "result": ["turn": ["id": turn]]])
            }
            if hook == "PreInvocation" {
                if !connection.sawPrompt, let text = body["lastUserInput"] as? String {
                    connection.sawPrompt = true
                    try await send("prompt", ["origin": "interactive", "text": text])
                }
                if let key = connection.pendingSteer, let command = claudeCommands[id]?.first(where: { string($0["id"]) == key }) {
                    connection.pendingSteer = nil
                    let prompt = Self.agyPrompt(session, command)
                    if let text = prompt.context {
                        var fields: Object = ["text": text, "turnId": turn, "receipt": key]
                        fields["contextParts"] = command["contextParts"]
                        try await send("context", fields)
                    }
                    try await send("ack", ["id": key, "result": ["turn": ["id": turn], "steered": true] as Object])
                    return ["injectSteps": [["userMessage": prompt.text]]]
                }
            }
        }
        guard operation == "agy-status" else { return [:] }
        let pending = body["tool_confirmation_pending"] as? Bool == true
        if connection.approval != pending {
            connection.approval = pending
            try await send(pending ? "attention" : "attention-resolved", ["tool": connection.approvalDetail, "dialogId": "agy-approval"])
        }
        if phase == "idle" || phase == "error", let turn = session.activeTurn {
            // statusLine and Stop are independent processes. On a fast finish
            // idle can reach us first. Leave time for Stop (and its transcript
            // flush) before treating an unsolicited idle as a keyboard Esc.
            if phase == "idle", !connection.interrupt, connection.stop == nil {
                try await Task.sleep(nanoseconds: 800_000_000)
                guard agySessions[id] === connection, connection.idle,
                      view.session(id)?.activeTurn == turn else { return [:] }
            }
            let stop = connection.stop
            let failed = phase == "error" || stop?["failed"] as? Bool == true
            var end: Object = ["kind": "completed", "turnId": turn, "answer": string(stop?["answer"]),
                               "model": session.modelChoice?.model ?? "", "reason": failed ? "error" : "stop",
                               "aborted": connection.interrupt || (!failed && stop == nil)]
            end["tokens"] = connection.tokens
            connection.stop = nil; connection.interrupt = false
            try await send("event", end)
            if let key = connection.pendingSteer {
                connection.pendingSteer = nil
                try await send("ack", ["id": key, "error": "Antigravity finished before it could take this steer. Send it as a new message."])
            }
            if let command = claudeCommands[id]?.first(where: { string($0["operation"]) == "interrupt" }) {
                try await send("ack", ["id": string(command["id"]), "result": Object()])
            }
        }
        return [:]
    }
}
