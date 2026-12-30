import Foundation
import YmuxProtocol

/// What an agent waits for the user to approve or answer, in one shape for every provider. Needs you, Inbox,
/// the goal manager, quick chat and the iPhone show it with one card and send back one of its responses.
public struct AgentRequestCard {
    public struct Option: Identifiable {
        public var id: String
        public var label: String
        /// "primary", "secondary" or "destructive".
        public var style: String
        /// What choosing it saves or changes, when the label can't say it all.
        public var note: String?
        /// What `answer` takes for it. An agent's own form (Codex) goes as it is, so an older host understands it too.
        public var response: Object
        public init(id: String, label: String, style: String = "secondary", note: String? = nil, response: Object? = nil) {
            self.id = id; self.label = label; self.style = style; self.note = note
            self.response = response ?? ["decision": id]
        }
    }
    public struct Question: Identifiable {
        public struct Choice {
            public var label: String
            public var detail: String
            /// What the choice looks like (a mockup, code), when the agent sent one.
            public var preview: String?
        }
        public var id: String
        public var header: String
        public var text: String
        public var choices: [Choice]
        public var multiple: Bool
        public var secret: Bool
        /// Only one of `choices` can be the answer.
        public var onlyChoices = false
        /// What the answer field says while it's empty, and what it starts with.
        public var placeholder: String?
        public var prefill: String?
    }
    /// A file the agent wants to change. `diff` has a `+`, `-` or space before each line.
    public struct Change {
        public var path: String
        /// "add", "delete", "replace" (a file's whole contents) or "update".
        public var kind: String
        public var movedTo: String?
        public var diff: String
    }

    public var title: String
    /// "execute", "edit", "read", "network", "mcp", "plan" or "question"; anything else has the general icon.
    public var kind: String
    public var command: String?
    /// The folder the command runs in.
    public var folder: String?
    public var path: String?
    /// An MCP server and tool, a host or an address.
    public var target: String?
    /// Other text the user needs to decide: a tool's arguments, a plan, the permissions asked for.
    public var detail: String?
    public var bypassSandbox = false
    public var reason: String?
    public var changes: [Change] = []
    /// The answers to choose from, or with `questions` what else can be done with them.
    public var options: [Option] = []
    public var questions: [Question] = []
    /// ymux can show it but only the agent's own terminal takes the answer.
    public var inTerminal = false
    /// Antigravity's "Allow similar" rules.
    public var supportsRuleBuilder = false
    public typealias RuleSuggestion = AgyApprovalRule.Suggestion
    public var suggestions: [RuleSuggestion] = []
    public var chainedWarning: String?

    init(title: String, kind: String = "") { self.title = title; self.kind = kind }

    /// The answers to `questions` as `answer` takes them, by question ID. nil while one is missing.
    public func response(answers: [String: [String]]) -> Object? {
        var response: Object = [:]
        for question in questions {
            let given = (answers[question.id] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !given.isEmpty else { return nil }
            response[question.id] = ["answers": given] as Object
        }
        return response.isEmpty ? nil : ["answers": response]
    }
}

public extension Attention {
    static let agyApproval = "agy/requestPermission"
    /// Questions Codex asked without waiting (`AskedQuestions`).
    static let codexAsked = "codex/askedQuestions"
    /// A dialog of a Pi extension, asked over Pi's own protocol (`HeadlessPi`).
    static let piDialog = "pi/dialog"
    /// Claude Code ignores what the folder's settings allow until the user trusts it (`HeadlessClaude`).
    static let folderTrust = "claude/folderTrust"

    /// Whether the agent stands still until it's answered. What ymux does with an idle agent (hands it messages, archives
    /// it, replaces it) waits only for these; the user sees both kinds in the same places.
    var holdsAgent: Bool { method != Self.codexAsked && method != Self.folderTrust }

    /// The request as a card; nil when ymux knows too little to show one, or the agent's terminal is the only place for it.
    var card: AgentRequestCard? {
        switch method {
        case Self.agyApproval, Self.folderTrust: return AgentRequestCard(normalized: params, title: title)
        case Self.piDialog: return AgentRequestCard(piDialog: params)
        case "claude/requestApproval", "claude/requestUserInput":
            guard params["toolTitle"] is String else { return nil }
            return AgentRequestCard(normalized: params, title: title)
        case "item/commandExecution/requestApproval": return AgentRequestCard(codexCommand: params)
        case "item/fileChange/requestApproval": return AgentRequestCard(codexFileChange: params)
        case "item/permissions/requestApproval": return AgentRequestCard(codexPermissions: params)
        case "item/tool/requestUserInput": return AgentRequestCard(codexQuestions: params)
        case Self.codexAsked: return AgentRequestCard(codexAsked: params)
        case "mcpServer/elicitation/request": return AgentRequestCard(codexElicitation: params)
        default: return nil
        }
    }
    /// Whether it's the open Codex request with this ID, as JSON. Other agents' requests have text there.
    func isCodexRequest(_ wire: String) -> Bool { jsonText(wireID) == wire }
    /// Whether the card takes the user's answer, rather than sending them to the agent's terminal.
    var isAnsweredInCard: Bool { card.map { !$0.inTerminal } ?? false }

    /// A client may name an option by its ID (the iPhone does); the agent gets that option's own response.
    func agentResponse(_ response: Object) -> Object {
        guard let id = response["decision"] as? String, let option = card?.options.first(where: { $0.id == id }) else { return response }
        return option.id == option.response["decision"] as? String ? response : option.response
    }
}

// MARK: - Antigravity and Claude Code: ymux writes these params itself

extension AgentRequestCard {
    init?(normalized p: Object, title fallback: String) {
        func text(_ key: String) -> String? { let value = string(p[key]); return value.isEmpty ? nil : value }
        self.init(title: text("toolTitle") ?? fallback, kind: string(p["toolKind"]))
        command = text("command"); folder = text("folder"); path = text("path"); reason = text("reason"); detail = text("detail")
        chainedWarning = text("chainedWarning")
        target = text("mcpServer").map { server in text("mcpTool").map { "\(server) / \($0)" } ?? server } ?? text("target")
        bypassSandbox = p["bypassSandbox"] as? Bool ?? false
        inTerminal = p["inTerminal"] as? Bool ?? false
        supportsRuleBuilder = p["supportsRuleBuilder"] as? Bool ?? false
        suggestions = (p["suggestions"] as? [Object] ?? []).compactMap { row in
            let pattern = string(row["pattern"]), id = string(row["id"]), label = string(row["label"])
            return pattern.isEmpty ? nil : AgyApprovalRule.Suggestion(id: id.isEmpty ? pattern : id, label: label.isEmpty ? pattern : label, pattern: pattern, patterns: row["patterns"] as? [String])
        }
        changes = (p["changes"] as? [Object] ?? []).map { Change(path: string($0["path"]), kind: string($0["kind"]), movedTo: $0["movedTo"] as? String, diff: string($0["diff"])) }
        questions = (p["questions"] as? [Object] ?? []).map { row in
            Question(id: string(row["id"]), header: string(row["header"]), text: string(row["question"]), choices: (row["options"] as? [Object] ?? []).map {
                Question.Choice(label: string($0["label"]), detail: string($0["description"]), preview: ($0["preview"] as? String).flatMap { $0.isEmpty ? nil : $0 })
            }, multiple: row["multiSelect"] as? Bool ?? false, secret: false)
        }
        guard !inTerminal, questions.isEmpty else { return }
        options = (p["options"] as? [Object] ?? []).compactMap { row in
            let id = string(row["id"]), label = string(row["label"]), style = string(row["style"])
            return id.isEmpty || label.isEmpty ? nil : Option(id: id, label: label, style: style.isEmpty ? "secondary" : style, note: row["note"] as? String)
        }
        if options.isEmpty { options = [Option(id: "allow_once", label: "Allow once", style: "primary"), Option(id: "deny", label: "Deny", style: "destructive")] }
    }
}

// MARK: - Pi: `extension_ui_request`s of its RPC mode

extension AgentRequestCard {
    private static let piAnswer = "answer"
    init?(piDialog p: Object) {
        let method = string(p["method"]), title = string(p["title"])
        func question(_ choices: [String], onlyChoices: Bool) -> Question {
            Question(id: Self.piAnswer, header: "", text: title, choices: choices.map { .init(label: $0, detail: "", preview: nil) }, multiple: false, secret: false,
                     onlyChoices: onlyChoices, placeholder: p["placeholder"] as? String, prefill: p["prefill"] as? String)
        }
        switch method {
        case "confirm":
            self.init(title: title.isEmpty ? "Confirm" : title)
            detail = (p["message"] as? String).flatMap { $0.isEmpty ? nil : Self.clip($0, 8000) }
            options = [Option(id: "yes", label: "Yes", style: "primary"), Option(id: "no", label: "No", style: "destructive")]
            return
        case "select": self.init(title: "Question", kind: "question"); questions = [question(p["options"] as? [String] ?? [], onlyChoices: true)]
        case "input", "editor": self.init(title: "Question", kind: "question"); questions = [question([], onlyChoices: false)]
        default: return nil
        }
        options = [Option(id: Self.dismiss, label: "Dismiss", note: "Closes this without an answer.")]
    }
    /// The user's answer as Pi takes it.
    static func piResponse(_ response: Object, to p: Object) throws -> Object {
        switch string(response["decision"]) {
        case "yes", "no": return ["confirmed": string(response["decision"]) == "yes"]
        case Self.dismiss: return ["cancelled": true]
        case "": break
        default: throw YmuxError.message("Unknown answer")
        }
        guard let value = (object(object(response["answers"])[Self.piAnswer])["answers"] as? [String])?.first, !value.isEmpty else { throw YmuxError.message("Answer the question first") }
        if let choices = p["options"] as? [String], !choices.contains(value) { throw YmuxError.message("Choose one of the listed answers") }
        return ["value": value]
    }
}

// MARK: - Codex: the app-server's own requests

extension AgentRequestCard {
    /// Where ymux keeps the changes of the file-change item a request is about; Codex sends them with the item, not with the request.
    static let codexChanges = "ymuxChanges"

    init(codexCommand p: Object) {
        let network = object(p["networkApprovalContext"]), host = string(network["host"]), input = string(p["kind"]) == "writeStdin"
        self.init(title: !host.isEmpty ? "Connect to \(host)" : input ? "Type into a running command" : "Run command", kind: host.isEmpty ? "execute" : "network")
        let shown = Self.withoutShell(string(p["command"]))
        command = shown.isEmpty ? nil : shown
        folder = (p["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        reason = (p["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let extra = Self.permissionLines(object(p["additionalPermissions"]))
        if !extra.isEmpty { detail = "Also asks for:\n" + extra.joined(separator: "\n") }
        let allowed = p["availableDecisions"] as? [Any] ?? Self.defaultDecisions(p)
        for decision in allowed {
            if let name = decision as? String {
                if name == "accept" { options.append(Option(id: "allow_once", label: "Allow once", style: "primary", response: ["decision": name])) }
                if name == "acceptForSession" {
                    options.append(Option(id: "allow_session", label: "Allow for session", note: host.isEmpty ? nil : "Every connection to \(host) in this session.", response: ["decision": name]))
                }
            } else if let rule = object(decision)["acceptWithExecpolicyAmendment"] {
                let prefix = Self.commandLine(object(rule)["execpolicy_amendment"] as? [String] ?? [])
                // Codex leaves these out too: a rule nobody can read.
                guard !prefix.isEmpty, !prefix.contains(where: \.isNewline) else { continue }
                options.append(Option(id: "allow_similar", label: "Always allow", note: "Saves a Codex rule: commands that start with `\(prefix)` run without asking, in every session.", response: ["decision": decision]))
            } else if let rule = object(decision)["applyNetworkPolicyAmendment"] {
                let amendment = object(object(rule)["network_policy_amendment"]), name = string(amendment["host"])
                guard string(amendment["action"]) == "allow", !name.isEmpty else { continue }
                options.append(Option(id: "allow_similar", label: "Always allow", note: "Saves a Codex rule: connections to \(name) are allowed in every session.", response: ["decision": decision]))
            }
        }
        // Codex's own Deny stops the turn (`cancel`); this one lets the agent go on another way.
        options.append(Option(id: "deny", label: "Deny", style: "destructive", response: ["decision": "decline"]))
    }
    /// What Codex offers when a request doesn't list it (`default_available_decisions`).
    private static func defaultDecisions(_ p: Object) -> [Any] {
        if !object(p["networkApprovalContext"]).isEmpty {
            let allow = (p["proposedNetworkPolicyAmendments"] as? [Object] ?? []).first { string($0["action"]) == "allow" }
            return ["accept", "acceptForSession"] + (allow.map { [["applyNetworkPolicyAmendment": ["network_policy_amendment": $0] as Object] as Object] } ?? [])
        }
        guard object(p["additionalPermissions"]).isEmpty, let rule = p["proposedExecpolicyAmendment"] as? [String] else { return ["accept"] }
        return ["accept", ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": rule] as Object] as Object]
    }

    init(codexFileChange p: Object) {
        let changes = (p[Self.codexChanges] as? [Object] ?? []).map { row in
            Change(path: string(row["path"]), kind: string(row["kind"]), movedTo: row["movedTo"] as? String, diff: string(row["diff"]))
        }
        let root = string(p["grantRoot"])
        self.init(title: !root.isEmpty ? "Edit files outside the workspace" : Self.editTitle(changes), kind: "edit")
        self.changes = changes
        reason = (p["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        path = root.isEmpty ? nil : root
        if changes.isEmpty, root.isEmpty { detail = "The changes are in the agent's terminal." }
        options = [Option(id: "allow_once", label: "Allow once", style: "primary", response: ["decision": "accept"]),
                   Option(id: "allow_session", label: "Allow for session", note: "Doesn't ask again about these files in this session.", response: ["decision": "acceptForSession"]),
                   Option(id: "deny", label: "Deny", style: "destructive", response: ["decision": "decline"])]
    }
    static func editTitle(_ changes: [Change]) -> String {
        guard let first = changes.first else { return "Edit files" }
        guard changes.count == 1 else { return "Edit \(changes.count) files" }
        let name = (first.path as NSString).lastPathComponent
        switch first.kind { case "add": return "Create \(name)"; case "delete": return "Delete \(name)"; default: return "Edit \(name)" }
    }
    /// The changes of a Codex `fileChange` item: every file, with diffs short enough to keep and send to a client.
    static func codexItemChanges(_ item: Object) -> [Object] {
        var left = diffLimit
        return (item["changes"] as? [Object] ?? []).map { change in
            let kind = string(object(change["kind"])["type"]), text = string(change["diff"])
            var row: Object = ["path": string(change["path"]), "kind": kind]
            if let moved = object(change["kind"])["move_path"] as? String { row["movedTo"] = moved }
            // A new or deleted file comes as its contents.
            let diff = clip(kind == "add" ? prefixed(text, "+") : kind == "delete" ? prefixed(text, "-") : text, max(left, 0))
            left -= diff.count; row["diff"] = diff
            return row
        }
    }

    init(codexPermissions p: Object) {
        self.init(title: "Get more access", kind: "")
        reason = (p["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let asked = object(p["permissions"]), lines = Self.permissionLines(asked)
        detail = lines.isEmpty ? jsonText(asked) : lines.joined(separator: "\n")
        // What isn't asked for comes as null, which isn't a grant.
        let granted = asked.filter { !($0.value is NSNull) }
        options = [Option(id: "allow_once", label: "Allow for this turn", style: "primary", response: ["permissions": granted, "scope": "turn"]),
                   Option(id: "allow_session", label: "Allow for session", response: ["permissions": granted, "scope": "session"]),
                   Option(id: "deny", label: "Deny", style: "destructive", response: ["permissions": Object(), "scope": "turn"])]
    }
    static func permissionLines(_ permissions: Object) -> [String] {
        var lines: [String] = []
        if object(permissions["network"])["enabled"] as? Bool == true { lines.append("Network access") }
        let files = object(permissions["fileSystem"])
        if let entries = files["entries"] as? [Object], !entries.isEmpty {
            for entry in entries {
                let verb = ["read": "Read", "write": "Write to", "deny": "No access to"][string(entry["access"])] ?? string(entry["access"])
                lines.append("\(verb) \(pathName(object(entry["path"])))")
            }
        } else {
            lines += (files["read"] as? [String] ?? []).map { "Read \($0)" } + (files["write"] as? [String] ?? []).map { "Write to \($0)" }
        }
        return lines
    }
    private static func pathName(_ path: Object) -> String {
        switch string(path["type"]) {
        case "path": return string(path["path"])
        case "glob_pattern": return "files matching " + string(path["pattern"])
        case "special":
            let value = object(path["value"]), sub = string(value["subpath"])
            let name = ["root": "the whole disk", "minimal": "system files", "project_roots": "the project's folders", "tmpdir": "the temporary folder", "slash_tmp": "/tmp"][string(value["kind"])] ?? string(value["path"])
            return sub.isEmpty ? name : "\(name) (\(sub))"
        default: return jsonText(path)
        }
    }

    init?(codexQuestions p: Object) {
        let rows = p["questions"] as? [Object] ?? []
        guard !rows.isEmpty else { return nil }
        self.init(title: rows.count == 1 ? "Question" : "\(rows.count) questions", kind: "question")
        questions = rows.map { row in
            Question(id: string(row["id"]), header: string(row["header"]), text: string(row["question"]), choices: (row["options"] as? [Object] ?? []).map {
                Question.Choice(label: string($0["label"]), detail: string($0["description"]), preview: nil)
            }, multiple: false, secret: row["isSecret"] as? Bool ?? false)
        }
    }

    static let dismiss = "dismiss"
    /// Questions the agent didn't wait for: the same card, which can also be put away unanswered.
    init?(codexAsked p: Object) {
        self.init(codexQuestions: p)
        reason = "The agent didn’t stop for this. Your answer goes to it as a message."
        options = [Option(id: Self.dismiss, label: "Dismiss", note: "Closes this without telling the agent.")]
    }

    /// An MCP server's request that's only a yes or no: Codex asks this way before it runs an MCP tool. A form or a web page stays in the terminal.
    init?(codexElicitation p: Object) {
        let meta = object(p["_meta"]), kind = string(meta["codex_approval_kind"])
        guard string(p["mode"]) == "form", object(object(p["requestedSchema"])["properties"]).isEmpty, kind.isEmpty || kind == "mcp_tool_call" else { return nil }
        let server = string(p["serverName"]), connector = string(meta["connector_name"]), tool = string(meta["tool_title"]).isEmpty ? string(meta["tool_name"]) : string(meta["tool_title"])
        self.init(title: kind.isEmpty ? "Answer an MCP server" : "Use an MCP tool", kind: "mcp")
        let from = connector.isEmpty ? server : connector
        target = from.isEmpty ? nil : tool.isEmpty ? from : "\(from) / \(tool)"
        reason = (p["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let shown = meta["tool_params_display"] as? [Object], !shown.isEmpty {
            detail = shown.map { row in
                let name = string(row["display_name"]).isEmpty ? string(row["name"]) : string(row["display_name"])
                return "\(name): \((row["value"] as? String) ?? jsonText(row["value"] ?? NSNull()))"
            }.joined(separator: "\n")
        } else if !object(meta["tool_params"]).isEmpty { detail = Self.fields(object(meta["tool_params"])) }
        detail = detail.map { Self.clip($0, 4000) }
        let persist = meta["persist"] as? [String] ?? (meta["persist"] as? String).map { [$0] } ?? []
        func reply(_ action: String, _ meta: Any = NSNull()) -> Object { ["action": action, "content": NSNull(), "_meta": meta] }
        options = [Option(id: "allow_once", label: "Allow once", style: "primary", response: reply("accept"))]
        if persist.contains("session") { options.append(Option(id: "allow_session", label: "Allow for session", response: reply("accept", ["persist": "session"] as Object))) }
        if persist.contains("always") { options.append(Option(id: "allow_similar", label: "Always allow", note: "Codex stops asking about this tool.", response: reply("accept", ["persist": "always"] as Object))) }
        options.append(Option(id: "deny", label: "Deny", style: "destructive", response: reply("decline")))
    }
}

// MARK: - Text

extension AgentRequestCard {
    static let diffLimit = 24_000

    /// Says that it was cut, because the user approves what they see.
    static func clip(_ text: String, _ limit: Int) -> String { text.count <= limit ? text : text.prefix(limit) + (limit > 0 ? "\n" : "") + "… (cut short)" }
    static func prefixed(_ text: String, _ mark: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines.map { mark + $0 }.joined(separator: "\n")
    }
    /// A tool's arguments, one per line.
    static func fields(_ input: Object) -> String {
        input.sorted { $0.key < $1.key }.map { "\($0.key): \(($0.value as? String) ?? jsonText($0.value))" }.joined(separator: "\n")
    }
    /// `/bin/zsh -lc 'git status'` → `git status`.
    static func withoutShell(_ command: String) -> String {
        words(command).flatMap(script) ?? command
    }
    /// A command line's words as a shell reads its quotes. nil when a quote isn't closed: the user approves what's
    /// shown, so what can't be read exactly is shown as it came.
    private static func words(_ line: String) -> [String]? {
        var words: [String] = [], word: String?, quote: Character?, rest = Substring(line)
        while let c = rest.popFirst() {
            switch (c, quote) {
            case ("'", "'"), ("\"", "\""): quote = nil
            case ("\\", nil):
                guard let next = rest.popFirst() else { return nil }
                word = (word ?? "") + String(next)
            case ("\\", "\""):
                // Inside double quotes a backslash only escapes these; before anything else it stays.
                if let next = rest.first, "$`\"\\".contains(next) { rest.removeFirst(); word = (word ?? "") + String(next) } else { word = (word ?? "") + "\\" }
            case ("'", nil), ("\"", nil): quote = c; word = word ?? ""
            case (_, nil) where c.isWhitespace: if let done = word { words.append(done); word = nil }
            default: word = (word ?? "") + String(c)
            }
        }
        guard quote == nil else { return nil }
        return words + (word.map { [$0] } ?? [])
    }
    private static func script(_ words: [String]) -> String? {
        guard words.count == 3, ["bash", "zsh", "sh"].contains((words[0] as NSString).lastPathComponent), ["-lc", "-c"].contains(words[1]) else { return nil }
        return words[2]
    }
    /// The words of a rule's command as you'd type them.
    static func commandLine(_ words: [String]) -> String {
        if let script = script(words) { return script }
        return words.map { word in
            let plain = !word.isEmpty && word.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_./:=@%+,~".unicodeScalars.contains($0) }
            return plain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}
