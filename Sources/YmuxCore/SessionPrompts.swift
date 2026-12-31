import Foundation
import YmuxProtocol

/// The phone's prompt to one of a goal's agents (#396): the user's own words, handed to the agent
/// exactly as if typed at its terminal on the Mac and submitted. Nothing of ymux's goes with them:
/// no "The user submitted through ymux" line, no application context, no tags, no turn policy.
/// It doesn't go through `send`: ymux doesn't queue, retry or track it; the agent's CLI does what
/// it does with what's typed (Claude Code holds it for the next turn while one runs; Codex and pi
/// take it into the running turn, as Return does there), and ymux sees the turn as it sees one the
/// user started in the terminal. What ymux already holds for the agent (its context, its policy)
/// stays held and goes with ymux's next message, as after a typed prompt.
/// The text may have reached the agent: its CLI didn't say. Sending it again could type it twice.
public struct SessionPromptUnconfirmed: LocalizedError {
    public var message: String
    public var errorDescription: String? { message }
}

/// The plugin of a Claude Code or pi agent that started before #396 would add ymux's own text.
public struct SessionPromptUnsupported: LocalizedError {
    public var provider: AgentProvider
    public var errorDescription: String? {
        "This agent's connection to ymux is older than ymux on your Mac and can't take your exact text. On the Mac, restart the agent (Restart lead on the goal page, or Agent ▸ Restart), or restart ymux, then send again."
    }
}

@MainActor extension Coordinator {
    /// The plugin feature that marks an agent's plugin as taking a verbatim prompt.
    nonisolated static let verbatimPromptFeature = "verbatim"
    /// How long the host waits for the agent's plugin to take the text: Claude Code's plugin answers
    /// within about two seconds, once the turn started or once Claude Code holds it behind a turn.
    nonisolated static let sessionPromptTimeout: TimeInterval = 20

    /// Why the user can't send this agent a prompt from the phone now; nil when they can. Its
    /// being at work isn't a reason: its CLI deals with that, as with typed text.
    public func sessionPromptBlocker(_ s: Session) -> String? { sessionPromptBlocker(s, canStart: canStartWork(provider: s.provider)) }
    /// `canStart`: `canStartWork(provider:)`, which looks for the CLI on disk, so a list asks once per provider.
    /// `answering`: for the answer that itself counts as being handed over.
    func sessionPromptBlocker(_ s: Session, canStart: Bool, answering: Bool = false) -> String? {
        if let failure = agyACPSessions[s.id]?.failure { return failure }
        if s.isHistoryOnly { return "It's a saved conversation, not a running agent." }
        if s.archived { return "It's archived." }
        if movingMark(ofSession: s.id) != nil { return "Its goal is moving to another host." }
        if switchingModels.contains(s.id) { return "Its model is being changed; send it in a moment." }
        if restartingAgents.contains(s.id) { return "It's restarting; send it in a moment." }
        if s.provider == .agy {
            guard canStart else { return "ymux on your Mac can't start Antigravity now." }
            if inFlight.contains(s.id) { return "ymux is handing it something right now; send it in a moment." }
            return nil
        }
        if s.provider.terminalHosted {
            guard canStart else { return "ymux on your Mac can't start \(s.provider.title) now." }
            // Known only while it's connected; one that starts later starts with this build's plugin.
            if claudeReady.contains(s.id), claudePluginFeatures[s.id]?.contains(Self.verbatimPromptFeature) != true { return SessionPromptUnsupported(provider: s.provider).errorDescription }
            return nil
        }
        if !client.connected { return "ymux on your Mac isn't connected to Codex." }
        if s.threadID.isEmpty { return "It hasn't started yet." }
        if inFlight.contains(s.id), !answering { return "ymux is handing it something right now; send it in a moment." }
        return nil
    }

    /// Hands `text` to the agent as the user's own prompt. Throws when it wasn't handed over, with
    /// the reason (Claude Code's own words when it refused, for example a text that starts with `/`).
    /// `steers: false` throws `SessionTurnRunning` rather than add the text to a running Codex turn.
    public func promptSession(_ id: String, text: String, steers: Bool = true) async throws -> HostAPI.SessionPromptOutcome {
        try await promptSession(id, text: text, steers: steers) {}
    }
    /// `answering`: the text answers a question of Codex's and `beforeCodex` throws when it's out of date by the time it would go to Codex.
    func promptSession(_ id: String, text: String, steers: Bool = true, answering: Bool = false, beforeCodex: @MainActor () throws -> Void) async throws -> HostAPI.SessionPromptOutcome {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw YmuxError.message("Type something to send") }
        guard text.count <= 32000 else { throw YmuxError.message("A prompt can have at most 32000 characters") }
        try ensureSessionNotMoving(id)
        guard let s = state.sessions.first(where: { $0.id == id }) else { throw YmuxError.message("Unknown session") }
        if let blocker = sessionPromptBlocker(s, canStart: canStartWork(provider: s.provider), answering: answering) { throw YmuxError.message(blocker) }
        // A key typed at a hibernated agent's terminal resumes it (#390); here the text then goes in.
        try await wake(id, for: .user)
        guard let current = state.sessions.first(where: { $0.id == id }), !current.archived else { throw YmuxError.message("Unknown session") }
        // A reply can arrive before the command is acknowledged. Claude's own submissions
        // bypass its prompt hook and Pi reports only interactive input. answerAskedQuestions
        // records Codex answers itself once it knows they reached the agent.
        func submit<T>(_ send: () async throws -> T) async throws -> T {
            guard !answering, let path = discussionPath(id) else { return try await send() }
            let trigger = state[keyPath: path]?.turnTrigger
            let entry = recordDiscussionUserMessage(id, text: text, typed: true)
            do { return try await send() }
            // ACP throws only before starting its prompt task. Keep uncertain deliveries.
            catch where error is NothingDelivered || current.provider == .agy {
                if let entry {
                    if let trigger, state[keyPath: path]?.entries.last?.id == entry {
                        noteDiscussionTurnTrigger(id, trigger: trigger)
                    }
                    removeDiscussionEntry(id, entryID: entry)
                }
                throw error
            }
        }
        let outcome: HostAPI.SessionPromptOutcome
        if current.provider == .agy {
            outcome = try await submit { try await promptAgySession(id, text: text, steers: steers) }
        } else if current.provider.terminalHosted {
            try await ensureTerminalCLI(id)
            guard claudePluginFeatures[id]?.contains(Self.verbatimPromptFeature) == true else { throw SessionPromptUnsupported(provider: current.provider) }
            let result: Object
            do {
                result = try await submit { try await claudeCommand(id, operation: "verbatim", fields: ["text": text], timeout: Self.sessionPromptTimeout) }
            } catch let refused as ClaudeRefused { throw YmuxError.message(Self.pluginError(refused.message)) }
            catch where error.localizedDescription.contains("did not acknowledge") || error.localizedDescription.contains("outcome is unknown") {
                throw SessionPromptUnconfirmed(message: "\(current.provider.title) didn't confirm that it took your text. Look at the agent's terminal on the Mac before sending it again.")
            }
            outcome = result["queued"] as? Bool == true ? .queued : result["steered"] as? Bool == true ? .steered : .started
        } else {
            if let blocker = sessionPromptBlocker(current, canStart: canStartWork(provider: current.provider), answering: answering) { throw YmuxError.message(blocker) }
            // Launch didn't resume this finished goal's thread (#210).
            if deferredThreads.contains(id) { try await refresh(id) }
            guard let session = state.sessions.first(where: { $0.id == id }) else { throw YmuxError.message("Unknown session") }
            guard steers || session.activeTurn == nil else { throw SessionTurnRunning() }
            try beforeCodex()
            let input: [Object] = [["type": "text", "text": text]]
            do {
                outcome = try await submit {
                    if let turn = session.activeTurn {
                        // Return in Codex's terminal during a turn steers it.
                        _ = try await client.call("turn/steer", ["threadId": session.threadID, "expectedTurnId": turn, "input": input])
                        return .steered
                    }
                    _ = try await client.call("turn/start", ["threadId": session.threadID, "input": input])
                    return .started
                }
            } catch where !(error is NothingDelivered) {
                throw SessionPromptUnconfirmed(message: "Codex didn't confirm that it took your text (\(error.localizedDescription)). Look at the agent on the Mac before sending it again.")
            }
        }
        // As a prompt typed at its terminal: it's the agent's instruction now, and a wait for messages ends.
        if let i = state.sessions.firstIndex(where: { $0.id == id }) {
            let shown = CodexQuestionReply.shown(text)
            if state.sessions[i].intent != shown { state.sessions[i].intent = shown; state.sessions[i].revision += 1 }
            try? persist("session.prompt")
        }
        finishInboxWait(id, reason: "New input received")
        return outcome
    }

    /// The plugin's answer without the JavaScript error's class ("Error: ", "HooksError: ") in front
    /// of the CLI's own words.
    nonisolated static func pluginError(_ message: String) -> String {
        guard let range = message.range(of: #"^[A-Za-z]*Error: "#, options: .regularExpression) else { return message }
        return String(message[range.upperBound...])
    }
}
