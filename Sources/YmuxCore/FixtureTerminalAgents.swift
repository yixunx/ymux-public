import Foundation
import YmuxProtocol

/// A stand-in for a Claude Code agent's ymux plugin in disposable fixtures (`ymux-probe
/// --phone-fixture`, #396): the agent counts as connected, and the phone's prompts are answered
/// as the real plugin and Claude Code answer them, without a process or a model. An idle agent
/// starts a turn that ends `turnSeconds` later; a working one holds the text for its next turn;
/// a text that starts with `/` is refused in Claude Code's words. `verbatim: false` is a plugin
/// from before #396. Nothing else is answered.
@MainActor extension Coordinator {
    public func connectFixtureTerminalAgent(_ id: String, verbatim: Bool = true, turnSeconds: TimeInterval = 3, received: @escaping @MainActor (String) -> Void) {
        let binding = "fixture-binding"
        claudeReady.insert(id); claudeHeartbeats[id] = Date(); claudePlugins[id] = directory.appendingPathComponent(binding)
        claudePluginFeatures[id] = verbatim ? ["commands", Self.verbatimPromptFeature] : ["commands"]
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let session = self.state.sessions.first(where: { $0.id == id }), !session.archived else { return }
                self.claudeHeartbeats[id] = Date()
                if let command = self.claudeCommands[id]?.first, string(command["operation"]) == "verbatim" {
                    let text = string(command["text"])
                    var answer: Object = ["id": string(command["id"]), "binding": binding]
                    if text.hasPrefix("/") || text.drop(while: \.isWhitespace).hasPrefix("/") {
                        answer["error"] = "HooksError: ymux: prompt.submit: submits a prompt to the model; a text beginning with / would run a command as the user; run one with $.command.run({ command }) (host check)"
                    } else if session.activeTurn != nil {
                        received(text); answer["result"] = ["queued": true]
                    } else {
                        received(text)
                        let turn = "fixture-turn-" + UUID().uuidString.prefix(8)
                        if let i = self.state.sessions.firstIndex(where: { $0.id == id }) { self.state.sessions[i].activeTurn = turn; self.state.sessions[i].activity = "Running" }
                        answer["result"] = ["turn": ["id": turn]]
                        Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: UInt64(turnSeconds * 1_000_000_000))
                            guard let self, let i = self.state.sessions.firstIndex(where: { $0.id == id }), self.state.sessions[i].activeTurn == turn else { return }
                            self.state.sessions[i].activeTurn = nil; self.state.sessions[i].activity = "Idle"
                        }
                    }
                    _ = try? await self.claudeRequest(id, operation: "ack", body: answer)
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }
    /// Shows the agent as hibernated (#390), for a fixture's screens; nothing is stopped.
    public func markFixtureHibernated(_ id: String) {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        state.sessions[i].hibernatedAt = Date()
    }
    /// Shows the agent in the panel with these items added to its conversation, as its CLI's events would.
    public func addToFixtureConversation(_ id: String, _ items: [AgentFeedItem], steps: [AgentFeedStep]? = nil, status: String? = nil) {
        guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { return }
        state.sessions[i].headless = true
        if sessionFeeds[id] == nil { sessionFeeds[id] = SessionFeed(sessionID: id, threadID: state.sessions[i].threadID) }
        feed(id) { feed in
            for item in items { feed.upsert(item) }
            if let steps { feed.steps = steps }
            feed.activeStatus = status
        }
    }
}
