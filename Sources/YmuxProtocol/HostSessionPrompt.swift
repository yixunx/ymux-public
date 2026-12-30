import Foundation

/// A goal's agents and typing into one of them (feature `session.prompt`, #396). The phone's goal
/// page lists the goal's lead and workers with their state, and sends one of them a text exactly as
/// if the user had typed it at its terminal on the Mac: nothing of ymux's goes with it.
extension HostAPI {
    /// One of a goal's agents as the phone lists it: its lead, its workers and its subgoals'.
    public struct AgentStatus: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var title: String
        /// "Lead" or "Worker", "of <subgoal>" for a subgoal's agent (Mark as Done's words).
        public var role: String
        public var isLead: Bool
        /// claude, codex or pi; an unknown provider is shown as an agent.
        public var provider: String
        public var model: String?
        /// The agent's `AgentPhase` (needsYou, running, waiting, idle, unknown) and its label.
        public var phase: String
        public var phaseTitle: String
        /// What it's doing, when that says more than the phase: "Approval needed", "Background task: …".
        public var detail: String?
        /// Hibernated (#390): stopped to free memory; a prompt resumes it first.
        public var hibernated: Bool?
        /// Why it can't be sent a prompt now, in the Mac's words; nil when it can.
        public var promptBlocker: String?
        /// It shows in the panel, so `session.timeline` has its conversation (feature `session.timeline`).
        public var panel: Bool?

        public init(id: String, title: String, role: String, isLead: Bool, provider: String, model: String? = nil, phase: String, phaseTitle: String, detail: String? = nil, hibernated: Bool? = nil, promptBlocker: String? = nil) {
            self.id = id; self.title = title; self.role = role; self.isLead = isLead; self.provider = provider; self.model = model
            self.phase = phase; self.phaseTitle = phaseTitle; self.detail = detail; self.hibernated = hibernated; self.promptBlocker = promptBlocker
        }
    }

    /// `session.prompt`: type `text` into the agent's prompt and submit it, as at its terminal.
    public struct SessionPrompt: Codable, Sendable, Equatable {
        public var goalID: String
        public var sessionID: String
        public var text: String
        public var requestID: String
        public init(goalID: String, sessionID: String, text: String, requestID: String) { self.goalID = goalID; self.sessionID = sessionID; self.text = text; self.requestID = requestID }
    }

    /// What became of a prompt (`CommandResult.outcome`).
    public enum SessionPromptOutcome: String, Sendable {
        /// The agent was idle and its turn started with the text.
        case started
        /// The agent was working: its own CLI holds the text for its next turn (Claude Code), as
        /// it holds what's typed during a turn.
        case queued
        /// The agent was working and took the text into its current turn (Codex, pi), as Return does there.
        case steered
    }

    /// Texts longer than this are refused, as a goal message is.
    public static let sessionPromptLimit = 32000
}

extension HostClient {
    /// Sends `text` to one of the goal's agents (#396). Only while connected: the user chose the
    /// agent by what it's doing now, so it isn't queued for later. A repeat with the same
    /// `requestID` (the answer was lost) doesn't type it twice.
    public func promptSession(goalID: String, sessionID: String, text: String, requestID: String = UUID().uuidString) async throws -> HostAPI.CommandResult {
        guard supports(.sessionPrompt) else { throw HostAPI.Failure(.unknownMethod, "Update ymux on your Mac to send to an agent from here") }
        // The host may resume a hibernated agent first, and waits up to 20 s for its CLI to take the text.
        return try await call(.sessionPrompt, HostAPI.SessionPrompt(goalID: goalID, sessionID: sessionID, text: text, requestID: requestID), timeout: 60)
    }
}
