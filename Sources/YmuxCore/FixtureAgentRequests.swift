import Foundation

/// What agents ask the user, for fixtures and Dev captures: Claude Code's go through the plugin's own
/// `dialog` request, held until they're answered as the real plugin holds them, and Codex's are the
/// app-server's params and Pi's its RPC dialogs. No process and no model.
public enum FixtureAgentRequest: String, CaseIterable, Sendable {
    case command, edit, question, questions, terminal, codexCommand, codexEdit, codexAsked, piSelect, piEditor

    var claude: Object? {
        switch self {
        case .command: return ["tool": "Bash", "answerable": true, "input": ["command": "git push origin fence-plans", "description": "Push the fence plans"] as Object,
            "suggestions": [["type": "addRules", "behavior": "allow", "destination": "localSettings", "rules": [["toolName": "Bash", "ruleContent": "git push:*"]]]] as [Object]]
        case .edit: return ["tool": "Edit", "answerable": true, "input": ["file_path": "/Garden/fence/plan.md",
            "old_string": "Posts: 12, every 2.4 m\nPanels: spruce", "new_string": "Posts: 15, every 1.8 m\nPanels: larch\nGate: 1 m wide, on the path"] as Object]
        case .question: return ["tool": "AskUserQuestion", "answerable": true, "input": ["questions": [
            ["question": "Which wood should I order?", "header": "Wood", "multiSelect": false, "options": [
                ["label": "Larch", "description": "Lasts longest without paint."], ["label": "Spruce", "description": "Cheapest, needs paint every few years."]]]] as [Object]] as Object]
        case .questions: return ["tool": "AskUserQuestion", "answerable": true, "input": ["questions": [
            ["question": "How high should the fence be?", "header": "Height", "multiSelect": false, "options": [
                ["label": "1.2 m", "description": "You can look over it.", "preview": "Height: 1.2 m\nPosts: 1.8 m"], ["label": "1.8 m", "description": "Needs a permit next to the road."]]],
            ["question": "Which sides should I start with?", "header": "Sides", "multiSelect": true, "options": [
                ["label": "Road", "description": ""], ["label": "Neighbour", "description": ""], ["label": "Orchard", "description": ""]]]] as [Object]] as Object]
        case .terminal: return ["tool": "Bash", "answerable": false, "reason": "Your organization asks before commands that delete files.",
            "input": ["command": "rm -rf old-fence/photos", "description": "Delete the old photos"] as Object]
        case .codexCommand, .codexEdit, .codexAsked, .piSelect, .piEditor: return nil
        }
    }
    var shown: (method: String, params: Object)? {
        switch self {
        case .codexCommand: return ("item/commandExecution/requestApproval", ["command": "/bin/zsh -lc 'npm publish --tag next'", "reason": "Publishing needs network access.",
            "availableDecisions": ["accept", ["acceptWithExecpolicyAmendment": ["execpolicy_amendment": ["npm", "publish"]] as Object] as Object, "cancel"] as [Any]])
        case .codexEdit: return ("item/fileChange/requestApproval", [AgentRequestCard.codexChanges: [
            ["path": "/Garden/fence/materials.csv", "kind": "add", "diff": (1...20).map { "+panel \($0),larch,1.8 m" }.joined(separator: "\n")],
            ["path": "/Garden/fence/budget.md", "kind": "update", "diff": "@@ -3,2 +3,2 @@\n Posts: 180\n-Panels: 640\n+Panels: 790"]] as [Object]])
        case .piSelect: return (Attention.piDialog, ["method": "select", "title": "Which saw should I use?", "options": ["Table saw", "Hand saw"]])
        case .piEditor: return (Attention.piDialog, ["method": "editor", "title": "Edit the note for the timber yard", "prefill": "12 slats, 1800 mm, larch.\nPlease deliver before noon."])
        default: return nil
        }
    }
    /// The agent message Codex makes of questions it doesn't wait for.
    var codexItem: Object? {
        guard self == .codexAsked else { return nil }
        return ["type": "agentMessage", "id": "fixture-" + rawValue, "delivery": "async", "phase": "final_answer", "text": "", "questions": [
            ["title": "The permit for 1.8 m takes three weeks. Should I apply for it now, or plan with 1.2 m?", "options": ["Apply now", "Plan with 1.2 m"]],
            ["title": "Who should get the invoice?"]] as [Object]]
    }
}

@MainActor extension Coordinator {
    /// The agent asks this. `answered` gets the answer as the plugin would, in JSON; nothing answers Codex's and Pi's.
    public func askFixtureUser(_ id: String, _ request: FixtureAgentRequest, answered: @escaping @MainActor (String) -> Void = { _ in }) {
        let dialogID = "fixture-" + request.rawValue
        if let item = request.codexItem { _ = noteAskedQuestions(id, item: item); return }
        if let shown = request.shown {
            attention.append(Attention(id: "\(id):\(dialogID)", wireID: 0, method: shown.method, params: shown.params, sessionID: id, generation: 0))
            return
        }
        guard let fields = request.claude else { return }
        if claudePlugins[id] == nil { claudePlugins[id] = directory.appendingPathComponent("fixture-binding") }
        claudeClosedDialogs.remove("claude:\(id):\(dialogID)")
        let holds = fields["answerable"] as? Bool == true
        let body = fields.merging(["dialogId": dialogID, "hold": holds, "binding": claudePlugins[id]?.lastPathComponent ?? ""]) { $1 }
        Task { @MainActor [weak self] in
            repeat {
                guard let reply = try? await self?.claudeRequest(id, operation: "dialog", body: body) else { return }
                if let answer = reply["answer"] { answered(jsonText(answer)); return }
                if reply["closed"] as? Bool == true || reply["unknown"] as? Bool == true { return }
            } while holds
        }
    }
    /// Run the real permission gate and answer path without starting a process. Keep every
    /// fixture rule (including a phone's Forever response) inside this disposable host.
    public func askFixtureCommand(_ id: String, name: String, command: String, unsandboxed: Bool = false) throws {
        agySettingsURL = directory.appendingPathComponent("fixture-agy.json")
        let client = try AgyACPClient(executable: "/usr/bin/false", cwd: directory.path, addDirs: [], environment: [:])
        let acp = AgyACPSession(sessionID: id, client: client)
        agyACPSessions[id] = acp
        agySessionRules[id] = [AgyApprovalRule(pattern: "command(git status)")]
        let args: Object = ["CommandLine": command, "BypassSandbox": unsandboxed]
        let tool: Object = ["name": "run_command", "toolCallId": "fixture-" + name, "kind": "execute", "args": args]
        handleAgyPermissionRequest(id, acp: acp, wireID: name, params: ["toolCall": tool])
    }

    /// Withdraws every request, unanswered.
    public func clearFixtureRequests() {
        claudeDialogs = [:]; attention = []
        for i in state.sessions.indices { state.sessions[i].askedQuestions = nil }
    }
}
