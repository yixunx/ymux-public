import Foundation
import YmuxProtocol

/// A call that an agent's own permission system denied (#477; docs/architecture.md, "Allowing a
/// denied call"). ymux makes one only from what the agent's CLI reports, never from what an agent
/// says. It doesn't hold, delay or let through any call: when the user allows one, ymux sends the
/// agent a message in their name, and its permission system decides about the next try.
public struct DeniedCall: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    /// The conversation it's in. Permission given in one says nothing in another.
    public var threadID: String
    /// The turn that made the call, so the report of that turn's end can name it.
    var turnID: String?
    /// `{"tool":…,"input":{…}}`, as the CLI reported the call. The same text is the same call.
    public var call: String
    /// The permission system's own words.
    public var reason: String
    public var deniedAt: Date
    /// When ymux sent the agent the user's permission.
    public var allowedAt: Date?
    /// It was denied once more after that.
    public var deniedAgain: Bool?
    /// The user's permission is on its way, or the call hasn't been tried since it arrived.
    var isAllowed: Bool { allowedAt != nil && deniedAgain != true }

    /// How many a session keeps.
    static let limit = 5
    /// The longest permission with a button, so the window can show all of it.
    static let textLimit = 2000, lineLimit = 40

    // MARK: What it does

    private var fields: Object { (try? JSONSerialization.jsonObject(with: Data(call.utf8))) as? Object ?? [:] }
    public var tool: String { fields["tool"] as? String ?? "" }
    /// The command, for a shell call with nothing else in it that changes what runs.
    private static func command(_ fields: Object) -> String? {
        guard ["Bash", codexShell].contains(string(fields["tool"])), let input = fields["input"] as? Object, input.count == 1 else { return nil }
        return input["command"] as? String
    }
    private static func json(_ value: Any, pretty: Bool) -> String {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        if pretty { options.insert(.prettyPrinted) }
        return (try? JSONSerialization.data(withJSONObject: value, options: options)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
    /// One line for agents' lists: the command, or the tool and its input, cut to `limit` characters.
    func summary(limit: Int = 200) -> String {
        let fields = fields
        let text = Self.command(fields) ?? string(fields["tool"]) + " " + ((fields["start"] as? String) ?? Self.json(fields["input"] ?? Object(), pretty: false))
        let line = String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit * 4).map { Self.isVisible($0) && $0 != "\n" ? $0 : " " }))
        return line.count > limit ? line.prefix(limit - 1) + "…" : line
    }

    // MARK: The user's permission

    /// What Allow sends, or why the user has to answer in the agent's terminal instead.
    /// The classifier that denied the call reads it as the user's message, and it counts only when
    /// it names the call: the call comes from the CLI's report, never from an agent's version.
    public func permission(similar: Bool) -> Result<String, Unshowable> {
        let fields = fields
        guard fields["partial"] as? Bool != true else { return .failure(.partial) }
        guard fields["long"] == nil else { return .failure(.long) }
        let text: String
        if let command = Self.command(fields) {
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.partial) }
            let inline = !command.contains("\n") && !command.contains("`")
            text = (inline ? "I allow this command: `\(command)`" : "I allow this command:\n" + Self.fenced(command)) + "\nGo ahead and run it exactly as written."
        } else {
            guard let tool = fields["tool"] as? String, !tool.isEmpty, let input = fields["input"] as? Object, !tool.contains("\n"), !tool.contains("`") else { return .failure(.partial) }
            text = "I allow this \(tool) call, with exactly this input:\n" + Self.fenced(Self.json(input, pretty: true), "json") + "\nGo ahead and make it exactly as written."
        }
        // The record too: parsing it can drop a character (a byte order mark, on Linux).
        guard (text + call).unicodeScalars.allSatisfy(Self.isVisible) else { return .failure(.hidden) }
        guard text.count <= Self.textLimit, text.split(separator: "\n", omittingEmptySubsequences: false).count <= Self.lineLimit else { return .failure(.long) }
        return .success(similar ? text + "\n" + Self.similarLine : text)
    }
    public static let similarLine = "Similar commands are fine too from now on in this conversation; you don't need to ask me again for those."

    public enum Unshowable: Error, Equatable, Sendable {
        case hidden, long, partial
        public var message: String {
            switch self {
            case .hidden: "It has characters that can’t be shown, such as control or zero-width characters, so ymux can’t allow it for you."
            case .long: "It’s too long to show here in full, so ymux can’t allow it for you."
            case .partial: "ymux can’t see everything it does, so it can’t allow it for you."
            }
        }
    }
    /// In a fence longer than any run of backticks in it.
    private static func fenced(_ text: String, _ language: String = "") -> String {
        var longest = 0, run = 0
        for c in text.unicodeScalars { run = c == "`" ? run + 1 : 0; longest = max(longest, run) }
        let fence = String(repeating: "`", count: max(3, longest + 1))
        return fence + language + "\n" + text + (text.hasSuffix("\n") ? "" : "\n") + fence
    }
    /// Whether the user sees this character as what it is. Not so for control and zero-width ones,
    /// those that change the direction of text, and spaces that look like the ordinary one.
    static func isVisible(_ c: Unicode.Scalar) -> Bool {
        if c == " " || c == "\n" || c == "\t" { return true }
        if c.properties.isDefaultIgnorableCodePoint || c == "\u{2800}" { return false }
        switch c.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .surrogate, .privateUse, .unassigned: return false
        default: return true
        }
    }
}

/// The denied call a request to the user asks about, and how sending the user's permission went.
public struct DeniedCallLink: Codable, Equatable, Sendable {
    public enum Delivery: String, Codable, Sendable {
        /// The user allowed it; the agent's turn has to end first.
        case waiting
        case sending
        /// Nothing reached the agent.
        case failed
        /// It may have reached the agent.
        case unconfirmed
    }
    public var id: String
    public var delivery: Delivery?
    /// Why it failed, or what isn't known.
    public var problem: String?
    /// How many times the user has allowed it. A remote host takes each number once (`startAllowing`).
    public var attempts: Int?
    public init(id: String) { self.id = id }
    public var isUnderWay: Bool { delivery == .waiting || delivery == .sending }
    /// The link after ymux restarted, or after its goal moved to another host: nothing is under way any more.
    var interrupted: DeniedCallLink {
        guard isUnderWay else { return self }
        var link = self
        link.delivery = delivery == .sending ? .unconfirmed : .failed
        link.problem = delivery == .sending ? "ymux restarted while it was sending this." : "ymux restarted before the agent’s turn ended."
        return link
    }
}

/// What a request about a denied call shows.
public struct DeniedCallRequest: Equatable, Sendable {
    public let link: DeniedCallLink
    public let call: DeniedCall
    public let sessionID: String
    /// The denied agent, as the window names it in a sentence.
    public let agent: String
    /// What Allow sends; nil when only the agent's terminal can take the user's answer.
    public var text: String? { terminalOnly == nil ? try? call.permission(similar: false).get() : nil }
    /// Why the user answers in the agent's terminal.
    public var terminalOnly: String? {
        if call.deniedAgain == true { return "Denied again after you allowed it. Open its terminal and tell the agent there." }
        if case .failure(let reason) = call.permission(similar: false) { return reason.message + " Open its terminal and tell the agent there." }
        return nil
    }
}

extension WorkspaceView {
    /// The denied call an open request is about. Nil for any other request, and once the call can't
    /// be allowed any more: it ran, or its agent is archived, in another conversation or on another goal.
    public func deniedCallRequest(_ goal: Goal, _ action: String) -> DeniedCallRequest? {
        guard goal.status != "done", goal.humanActions.contains(action), let link = goal.deniedCallLinks?[action],
              let (session, call) = deniedCalls(of: goal).first(where: { $0.call.id == link.id }) else { return nil }
        return DeniedCallRequest(link: link, call: call, sessionID: session.id, agent: session.id == goal.managerID ? "the lead agent" : agentName(session))
    }
    /// The denied calls of the goal's lead and workers, in the conversations they have now, oldest first.
    func deniedCalls(of goal: Goal) -> [(session: Session, call: DeniedCall)] {
        state.sessions.filter { $0.deniedCalls != nil && !$0.archived && ($0.goalID == goal.id || $0.id == goal.managerID && $0.coordinatorGoalID == goal.id) }
            .flatMap { session in (session.deniedCalls ?? []).filter { $0.threadID == session.threadID }.map { (session, $0) } }
            .sorted { $0.1.deniedAt < $1.1.deniedAt }
    }
}

// MARK: Recording denials

@MainActor extension Coordinator {
    /// Whether the user can press the buttons where this host's goals are shown. If not, ymux
    /// neither records denials nor tells the agents about them. A server host (`ymuxd`) follows the
    /// Mac that connected last (`noteDeniedCallClient`).
    public static var offersDeniedCalls = true
    /// A Mac connected to this server host. What it said in its hello counts until the next one
    /// connects, also while it's away: it shows the request when it's back.
    func noteDeniedCallClient(hasButtons: Bool) {
        Self.offersDeniedCalls = hasButtons
        guard (state.settings.clientAllowsDeniedCalls == true) != hasButtons else { return }
        state.settings.clientAllowsDeniedCalls = hasButtons ? true : nil
        saveUI()
    }

    /// Records a call that the session's permission system denied; nil when ymux has no use for it.
    func noteDeniedCall(_ id: String, call: String, reason: String, now: Date = Date()) -> DeniedCall? {
        guard Self.offersDeniedCalls, let i = state.sessions.firstIndex(where: { $0.id == id }), !call.isEmpty, call.utf8.count <= 64000,
              state.sessions[i].goalID != nil || state.sessions[i].coordinatorGoalID != nil else { return nil }
        let threadID = state.sessions[i].threadID, reason = String(reason.prefix(500))
        var calls = (state.sessions[i].deniedCalls ?? []).filter { $0.threadID == threadID }
        var denied = DeniedCall(id: newDeniedCallID(), threadID: threadID, call: call, reason: reason, deniedAt: now)
        if let same = calls.firstIndex(where: { $0.call.utf8.elementsEqual(call.utf8) }) {
            // The same call again: a request about it stays the request about it.
            denied = calls.remove(at: same)
            denied.reason = reason; denied.deniedAt = now
            if denied.allowedAt != nil { denied.deniedAgain = true }
        }
        denied.turnID = state.sessions[i].activeTurn
        calls.append(denied)
        // Keep those that a request is about.
        let linked = Set((state.goals ?? []).flatMap { ($0.deniedCallLinks ?? [:]).values.map(\.id) })
        while calls.count > DeniedCall.limit, let old = calls.firstIndex(where: { !linked.contains($0.id) && $0.id != denied.id }) { calls.remove(at: old) }
        state.sessions[i].deniedCalls = calls
        saveUI()
        return denied
    }
    /// The call was let through this time, so there's nothing left to allow: a request about it
    /// becomes an ordinary one.
    func noteAllowedCallRan(_ id: String, call: String) {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }), let calls = state.sessions[i].deniedCalls,
              let ran = calls.first(where: { $0.threadID == state.sessions[i].threadID && $0.call.utf8.elementsEqual(call.utf8) }) else { return }
        let kept = calls.filter { $0.id != ran.id }
        state.sessions[i].deniedCalls = kept.isEmpty ? nil : kept
        saveUI()
    }
    private func newDeniedCallID() -> String {
        let used = Set(state.sessions.flatMap { ($0.deniedCalls ?? []).map(\.id) } + (state.goals ?? []).flatMap { ($0.deniedCallLinks ?? [:]).values.map(\.id) })
        while true {
            let id = "D-" + String((0..<5).map { _ in "abcdefghjkmnpqrstuvwxyz23456789".randomElement()! })
            if !used.contains(id) { return id }
        }
    }

    /// `denied-call` and `denied-call-ran` from Claude Code's plugin.
    func claudeDeniedCall(_ session: Session, operation: String, body: Object) -> Object {
        guard session.provider == .claude, string(body["threadId"]) == session.threadID else { return [:] }
        if operation == "denied-call-ran" { noteAllowedCallRan(session.id, call: string(body["call"])); return [:] }
        guard let denied = noteDeniedCall(session.id, call: string(body["call"]), reason: string(body["reason"])) else { return [:] }
        return ["id": denied.id, "note": Self.deniedCallNote(denied, lead: session.coordinatorGoalID != nil)]
    }
    /// What the agent reads beside the denial, so it needs no other call to learn the ID.
    static func deniedCallNote(_ call: DeniedCall, lead: Bool) -> String {
        "[ymux: this denial is \(call.id)." + (call.deniedAgain == true ? " The user had allowed this call in a message to you, and it was denied again." : "")
            + (lead ? " To ask the user about it, name that ID in denied_calls with your human_actions request.]" : " Don't work around it: end your turn and report it to your lead.]")
    }
    /// Codex's automatic reviewer judged an action (`item/autoApprovalReview/completed`).
    func noteCodexReview(_ sessionID: String, _ p: Object) {
        let review = object(p["review"]), action = object(p["action"])
        guard let call = Self.codexCall(action) else { return }
        switch string(review["status"]) {
        case "denied": _ = noteDeniedCall(sessionID, call: call, reason: string(review["rationale"]))
        case "approved": noteAllowedCallRan(sessionID, call: call)
        default: break
        }
    }
    /// The action as `DeniedCall.call`. Codex reports some actions without all they do (a patch's
    /// files without its changes, an MCP tool without its arguments): those are partial.
    nonisolated static func codexCall(_ action: Object) -> String? {
        var input = action
        guard let type = input.removeValue(forKey: "type") as? String, !type.isEmpty else { return nil }
        var call: Object
        switch type {
        case "command": call = ["tool": codexShell, "input": ["command": codexAgentCommand(string(input["command"]))]]
        case "execve": call = ["tool": "program", "input": ["program": input["program"] ?? "", "argv": input["argv"] ?? []]]
        case "networkAccess": call = ["tool": "network access", "input": input]
        default: call = ["tool": type, "input": input, "partial": true]
        }
        guard JSONSerialization.isValidJSONObject(call) else { return nil }
        if jsonText(call).count > deniedCallLimit { call = ["tool": string(call["tool"]), "long": jsonText(call).count, "start": String(jsonText(call["input"] ?? "").prefix(500))] }
        return jsonText(call)
    }
    /// The command the agent wrote, out of the one Codex reports, which starts with the shell that
    /// runs it: `/bin/zsh -lc 'git push'`. Any other comes back as it is.
    nonisolated static func codexAgentCommand(_ reported: String) -> String {
        var words: [String] = [], word = String.UnicodeScalarView(), started = false, quote: Unicode.Scalar?, escaped = false
        for c in reported.unicodeScalars {
            if escaped {
                if quote == "\"", !["\"", "\\", "$", "`", "\n"].contains(c) { word.append("\\") }
                if c != "\n" { word.append(c) }
                escaped = false
            } else if c == "\\", quote != "'" { escaped = true; started = true }
            else if let open = quote { if c == open { quote = nil } else { word.append(c) } }
            else if c == "'" || c == "\"" { quote = c; started = true }
            else if c == " " || c == "\t" || c == "\n" { if started { words.append(String(word)); word = .init(); started = false } }
            else { word.append(c); started = true }
        }
        guard quote == nil, !escaped else { return reported }
        if started { words.append(String(word)) }
        guard words.count == 3, ["zsh", "bash", "sh"].contains(words[0].split(separator: "/").last.map(String.init) ?? ""), ["-lc", "-c"].contains(words[1]) else { return reported }
        return words[2]
    }
}
/// The tool name ymux gives Codex's shell.
private let codexShell = "shell"
/// A longer call is recorded by its length and start; the plugin has the same limit.
private let deniedCallLimit = 8000

// MARK: What agents see

@MainActor extension Coordinator {
    /// Whether the session's `ymux_update_goal` has `denied_calls`; as with `action_choices`, a
    /// Codex thread keeps the tools it started with, and its requests stay ordinary ones.
    static func hasDeniedCalls(_ session: Session) -> Bool {
        offersDeniedCalls && (session.provider != .codex || (session.reviewToolRevision ?? 0) >= deniedCallsToolRevision)
    }
    /// What to do when the permission system denies a call. `linked`: the lead has `denied_calls`.
    static func deniedCallRules(lead: Bool, linked: Bool) -> String {
        guard lead else {
            return "If your permission system denies a call, don't work around it or have another agent do it: finish only what doesn't need it, then end your turn and report what was denied and why you need it. If the user then allows it in a message of their own, that covers only what it names, and only for you."
        }
        return "When the permission system denies a call of yours or of a worker, don't work around it or give it to another agent, and don't ask the user to run a ! command or change permission rules or settings. Ask them with a human_actions request, one sentence on what the agent wants to do and why, and end your turn; "
            + (linked ? "name the denial in denied_calls with it. ymux adds the exact call and buttons that tell the denied agent the user's answer, so leave out the command and other options, and don't archive that worker. "
                : "they can allow it by telling the denied agent in its own terminal, so don't archive that worker. ")
            + "Neither your message nor the user's reply in the discussion gives another agent permission, and what the user allows covers only that call, for that agent."
    }
    static func deniedCallInfo(_ call: DeniedCall, session: Session) -> Object {
        var info: Object = ["id": call.id, "session_id": session.id, "session": session.title, "call": call.summary(), "reason": call.reason, "denied_at": ISO8601DateFormatter().string(from: call.deniedAt)]
        if let allowed = call.allowedAt { info["allowed_at"] = ISO8601DateFormatter().string(from: allowed) }
        if call.deniedAgain == true { info["denied_again"] = true }
        return info
    }
    /// The `denied_calls` of `ymux_read_goal`: the goal's denied calls, with the request each is linked to.
    func deniedCallInfo(_ goal: Goal) -> [Object] {
        view.deniedCalls(of: goal).map { session, call in
            var info = Self.deniedCallInfo(call, session: session)
            if let index = goal.humanActions.firstIndex(where: { goal.deniedCallLinks?[$0]?.id == call.id }) { info["action"] = index }
            return info
        }
    }
    /// For the report that a worker's turn ended: the calls denied in that turn.
    func deniedCallReport(_ session: Session, turnID: String) -> String? {
        let calls = (session.deniedCalls ?? []).filter { $0.turnID == turnID && $0.threadID == session.threadID }
        guard Self.offersDeniedCalls, !calls.isEmpty else { return nil }
        return "[ymux: its permission system denied " + calls.map { call in
            "\(call.id): " + PromptText.neutralized(call.summary()) + (call.deniedAgain == true ? " (denied again after the user allowed it)" : "")
        }.joined(separator: "; ") + ". To ask the user, name the ID in denied_calls with your human_actions request. Don't archive this worker: what the user allows goes to it.]"
    }
}

/// `ymux_update_goal`'s `denied_calls`. As with `action_choices`, an entry that doesn't fit is
/// dropped with a warning, and its request is saved as an ordinary one.
enum DeniedCallRules {
    struct Parsed {
        /// The goal's links after the call; nil when the call didn't name `denied_calls`.
        var links: [String: DeniedCallLink]?
        var dropped: [String] = []
    }
    /// `actions` as for `ActionChoiceRules.parse`; `calls`: the denied calls of the goal's own sessions.
    static func parse(_ value: Any?, actions: [String], calls: [DeniedCall], previous: [String: DeniedCallLink]?) -> Parsed {
        guard let value else { return Parsed() }
        guard let list = value as? [Any] else { return Parsed(dropped: ["denied_calls must be an array of {action, id}; nothing changed"]) }
        var parsed = Parsed(links: [:])
        for (n, element) in list.enumerated() {
            guard let entry = element as? Object, let index = entry["action"] as? Int, actions.indices.contains(index), !actions[index].isEmpty else {
                parsed.dropped.append("entry \(n): action must be the index of a line in human_actions"); continue
            }
            let id = string(entry["id"]), label = "action \(index)"
            guard let call = calls.first(where: { $0.id == id }) else {
                parsed.dropped.append(label + ": \(id.prefix(40)) isn't a denied call of this goal's lead or workers now (an archived worker's doesn't count); the request has no buttons"); continue
            }
            guard !call.isAllowed else { parsed.dropped.append(label + ": the user already allowed \(id), and ymux told its agent; wait for the result"); continue }
            guard parsed.links?.values.contains(where: { $0.id == id }) != true else { parsed.dropped.append(label + ": \(id) already has a request"); continue }
            guard parsed.links?[actions[index]] == nil else { parsed.dropped.append(label + ": it already names another denied call; give \(id) its own request"); continue }
            // What the user already did with it stays, also when the request is reworded.
            parsed.links?[actions[index]] = previous?.values.first { $0.id == id } ?? DeniedCallLink(id: id)
        }
        return parsed
    }
    static func apply(_ parsed: Parsed, to goal: inout Goal) {
        if let links = parsed.links { goal.deniedCallLinks = links }
        goal.pruneActionChoices()
        // Its buttons are the answers.
        for action in (goal.deniedCallLinks ?? [:]).keys { goal.humanActionChoices?[action] = nil }
    }
}

// MARK: The user allows one

/// The agent's turn started again before the user's message could go in.
struct SessionTurnRunning: Error {}

@MainActor extension Coordinator {
    /// The user allowed a request's denied call: sends the agent `shown`, the text the window showed
    /// them, as their own message once its turn has ended, and tells the lead. Only a window calls
    /// this, of this Mac or, through `goal.allowDeniedCall`, of the Mac that shows a server host's
    /// goals. No agent tool or CLI operation does, and none may.
    public func allowDeniedCall(_ goalID: String, call: String, similar: Bool, shown: String) async throws {
        try await startAllowing(goalID, call: call, similar: similar, shown: shown)?.value
    }
    /// The same, returning the sending once it's under way; nil for a second click, or one in
    /// another window. `attempt`: the link's `attempts` that a remote window showed, so that a
    /// click that arrives late, or twice, is no new one.
    func startAllowing(_ goalID: String, call: String, attempt: Int? = nil, similar: Bool, shown: String) throws -> Task<Void, Error>? {
        try ensureGoalNotMoving(goalID)
        guard let (action, request) = openDeniedCall(goalID, call), request.terminalOnly == nil, try request.call.permission(similar: similar).get() == shown else { throw Self.requestChanged }
        let attempts = request.link.attempts ?? 0
        guard !request.link.isUnderWay, attempt == nil || attempt == attempts else { return nil }
        if let i = state.goals?.firstIndex(where: { $0.id == goalID }) { state.goals?[i].deniedCallLinks?[action]?.attempts = attempts + 1 }
        setDelivery(goalID, call, .waiting)
        return Task { try await sendPermission(goalID, action: action, request: request, shown: shown) }
    }
    /// The call's ID finds the request, which can be reworded meanwhile.
    private func sendPermission(_ goalID: String, action: String, request: DeniedCallRequest, shown: String) async throws {
        let sessionID = request.sessionID, call = request.call.id
        do {
            while true {
                // Claude Code holds the message behind a running turn itself. Codex would add it to the
                // turn, so it waits here; if the request goes away meanwhile, nothing is sent.
                while let session = state.sessions.first(where: { $0.id == sessionID }), !session.provider.terminalHosted, session.activeTurn != nil || inFlight.contains(sessionID) {
                    try await Task.sleep(nanoseconds: deniedCallPoll)
                    guard openDeniedCall(goalID, call)?.request.link.delivery == .waiting else { throw Self.requestChanged }
                }
                setDelivery(goalID, call, .sending)
                try await persistDurably("denied_call.sending")
                guard openDeniedCall(goalID, call)?.request.link.delivery == .sending else { throw Self.requestChanged }
                do { _ = try await promptSession(sessionID, text: shown, steers: false); break }
                catch is SessionTurnRunning { setDelivery(goalID, call, .waiting) }
            }
        } catch let unknown as SessionPromptUnconfirmed {
            setDelivery(goalID, call, .unconfirmed, unknown.message); return
        } catch {
            // Nothing was sent.
            // Claude Code repeats the prompt after a hook's refusal; the request already shows it.
            let reason = error.localizedDescription.components(separatedBy: "Original prompt:")[0].split(whereSeparator: \.isWhitespace).joined(separator: " ")
            setDelivery(goalID, call, .failed, String(reason.prefix(300)))
            if openDeniedCall(goalID, call) == nil { throw error }
            return
        }
        recordAllowed(goalID, action: openDeniedCall(goalID, call)?.action ?? action, request: request, text: shown)
    }
    static let requestChanged = YmuxError.message("This request changed, so nothing was sent. Look at it again.")
    /// The open request about a denied call.
    private func openDeniedCall(_ goalID: String, _ callID: String) -> (action: String, request: DeniedCallRequest)? {
        guard let goal = state.goals?.first(where: { $0.id == goalID }), let action = goal.deniedCallLinks?.first(where: { $0.value.id == callID })?.key,
              let request = view.deniedCallRequest(goal, action) else { return nil }
        return (action, request)
    }
    private func setDelivery(_ goalID: String, _ callID: String, _ delivery: DeniedCallLink.Delivery, _ problem: String? = nil) {
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), let action = state.goals?[i].deniedCallLinks?.first(where: { $0.value.id == callID })?.key else { return }
        state.goals?[i].deniedCallLinks?[action]?.delivery = delivery
        state.goals?[i].deniedCallLinks?[action]?.problem = problem
        saveUI()
    }
    /// The agent has the user's message. The request is answered, and the discussion says so.
    private func recordAllowed(_ goalID: String, action: String, request: DeniedCallRequest, text: String, now: Date = Date()) {
        if let s = state.sessions.firstIndex(where: { $0.id == request.sessionID }), let c = state.sessions[s].deniedCalls?.firstIndex(where: { $0.id == request.call.id }) {
            state.sessions[s].deniedCalls?[c].allowedAt = now; state.sessions[s].deniedCalls?[c].deniedAgain = nil
        }
        guard let i = state.goals?.firstIndex(where: { $0.id == goalID }), let goal = state.goals?[i] else { return }
        let toLead = goal.managerID == request.sessionID
        activateGoalForFeedback(goalID, userFeedbackAt: now)
        let body = "Allowed. ymux sent this to \(request.agent) as my message:\n\n" + text.split(separator: "\n", omittingEmptySubsequences: false).map { "> " + $0 }.joined(separator: "\n")
        let entryID = appendHumanLedgerEntry(goalID, action: action, reply: body, now: now)
        if let e = state.goals?[i].ledgerEntries?.lastIndex(where: { $0.id == entryID }) { state.goals?[i].ledgerEntries?[e].sentToSessionID = request.sessionID }
        state.goals?[i].humanActions.removeAll { $0 == action }
        state.goals?[i].pruneActionChoices()
        state.goals?[i].revision += 1; state.goals?[i].updatedAt = now
        if toLead {
            // The message starts the lead's turn; a second one about it would only get in its way.
            if let entryID { noteLedgerSeen(sessionID: goal.managerID, goalID: goalID, ids: [entryID]) }
        } else {
            appendHumanGoalMessage(goal, action: action, reply: body, entryID: entryID, event: Self.allowedCallNote(request.sessionID, agent: request.agent), now: now)
            queueGoalReview(goalID, reason: "The user replied to a human action. They allowed a worker's denied call, and ymux told the worker.")
        }
        do { try persist("denied_call.allowed") } catch { errorMessage = error.localizedDescription }
        guard !toLead else { return }
        if goal.status == "active" { wakeInbox(goal.managerID) }
        if goal.automaticOwner == true { scheduleGoalWork(goalID) }
    }
    /// For the lead, beside the user's reply.
    static func allowedCallNote(_ sessionID: String, agent: String) -> String {
        "ymux has already sent that text to \(agent) (session \(sessionID)) as the user's own message. Don't relay it or message that worker about it: set work_state=agent and end your turn, and its result comes to you. It allows only what it names, for that worker, and nothing for you or any other agent."
    }
    /// At launch: a message that was on its way when ymux quit may have arrived, and one that was
    /// still waiting was never sent.
    func recoverDeniedCallLinks() {
        for i in (state.goals ?? []).indices { state.goals?[i].deniedCallLinks = state.goals?[i].deniedCallLinks?.mapValues(\.interrupted) }
    }
}
