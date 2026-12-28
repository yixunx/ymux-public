import Foundation

/// A stable ID for the offered prefix, not the entire queue. Another message
/// can arrive before the plugin confirms that it received the first response.
struct ClaudeInputOffer: Codable, Equatable {
    let id: String
    let turn: String
    let count: Int
}

/// A conversation's human input is separate from agent mail. It never appears in the
/// agent inbox, needs no acknowledgement, and is never delayed by the typing grace period.
@MainActor extension Coordinator {
    func steerClaudeConversation(_ session: Session, text: String) throws {
        let id = session.id
        guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { throw YmuxError.message("Unknown session") }
        let before = state
        state.sessions[i].pendingClaudeInput = (session.pendingClaudeInput ?? []) + [text]
        state.sessions[i].intent = text
        state.sessions[i].revision += 1
        var receipt = ActionReceipt(sessionID: id, operation: "turn/steer", detail: String(text.prefix(500)))
        receipt.state = "Accepted"
        state.receipts = Array((state.receipts + [receipt]).suffix(300))
        do { try persist("claude.steer") } catch { state = before; throw error }
        humanMessageAt[id] = Date()
        finishInboxWait(id, reason: "Human input received; respond to the latest user instruction")
    }

    /// Offer the same prefix until the plugin reports it. Only a main-loop tool
    /// request names a turn. Older plugins leave the input for turn-end delivery.
    func offerClaudeInput(_ id: String, _ body: Object) -> Object {
        guard let i = stateCaches.sessionPositions(state.sessions)[id] else { return [:] }
        let session = state.sessions[i]
        guard session.provider == .claude, !session.archived,
              session.isGoalManager || session.isQuickChat || session.isSideChat,
              string(body["threadId"]) == session.threadID, let turn = session.activeTurn,
              !turn.isEmpty, string(body["turnId"]) == turn,
              let pending = session.pendingClaudeInput, !pending.isEmpty else { return [:] }
        let offer: ClaudeInputOffer
        if let current = session.claudeInputOffer, current.turn == turn {
            offer = current
        } else {
            offer = ClaudeInputOffer(id: UUID().uuidString, turn: turn, count: pending.count)
            state.sessions[i].claudeInputOffer = offer
            do { try persist("claude.input_offered") }
            catch { state.sessions[i].claudeInputOffer = nil; return [:] }
        }
        let text = pending.prefix(offer.count).map { "The user submitted through ymux while you were working:\n" + $0 }
        return ["inputID": offer.id, "text": text.joined(separator: "\n\n")]
    }

    /// Piggyback the receipt on the next tool, heartbeat or saved completion.
    /// Stale and repeated receipts cannot consume a newer batch.
    @discardableResult
    func confirmClaudeInput(_ i: Int, _ body: Object) -> Bool {
        let session = state.sessions[i]
        guard session.provider == .claude, let offer = session.claudeInputOffer,
              string(body["inputAck"]) == offer.id, string(body["threadId"]) == session.threadID,
              string(body["turnId"]) == offer.turn, session.activeTurn == offer.turn,
              let pending = session.pendingClaudeInput, pending.count >= offer.count else { return false }
        state.sessions[i].pendingClaudeInput = pending.count == offer.count ? nil : Array(pending.dropFirst(offer.count))
        state.sessions[i].claudeInputOffer = nil
        return true
    }

    /// No further tool call. Claim pending input in the same save as the next turn's
    /// dispatch receipt, so an immediate completion and a maintenance tick cannot both send it.
    func deliverClaudeInput(_ id: String) async {
        guard let session = view.session(id), !session.archived, session.provider == .claude,
              let input = session.pendingClaudeInput, !input.isEmpty,
              session.activeTurn == nil, session.activity == "Idle", canStartWork(provider: .claude),
              !inFlight.contains(id), !switchingModels.contains(id), !claudeStartingTurns.contains(id) else { return }
        do {
            try await send(id, text: input.joined(separator: "\n\n"), caller: "human", expectedRevision: session.revision,
                           pendingInput: input, onAccepted: { _ in })
        } catch {
            // A new input, another dispatch or a reconnect can win while send
            // awaits the provider. The maintenance tick retries pending work.
            guard let latest = view.session(id), !latest.archived, latest.provider == .claude,
                  latest.pendingClaudeInput == input, latest.revision == session.revision,
                  latest.activeTurn == nil, latest.activity == "Idle", canStartWork(provider: .claude),
                  !inFlight.contains(id), !switchingModels.contains(id), !claudeStartingTurns.contains(id),
                  !(error is CancellationError) else { return }
            errorMessage = error.localizedDescription
        }
    }
}
