import Foundation

extension Session {
    var hasPiHistory: Bool { provider == .pi || conversationHistory?.contains(where: { $0.provider == .pi }) == true }
}

extension Coordinator {
    static func piArguments(executable: String, session: Session, extensionFile: URL) throws -> [String] {
        guard let choice = session.modelChoice, choice.provider == .pi, !session.archived else { throw YmuxError.message("Prepare an active pi session before attaching") }
        var args = [executable]
        if session.isHibernated {
            guard let file = PiNativeSession.resumeFile(session) else { throw CannotWake(message: "Pi's saved conversation is missing or belongs to a different session.") }
            args += ["--session", file.path]
        } else { args += ["--session-id", session.threadID] }
        args += ["--model", choice.model, "--thinking", choice.effort, "-e", extensionFile.path]
        if session.readOnly { args += ["--tools", "read,grep,find,ls"] }
        if session.headless == true { args += ["--mode", "rpc"] }
        return args
    }
    func terminalCLIArguments(_ session: Session, history: ClaudeModeHistory.Reading? = nil, environment: [String: String]? = nil) throws -> [String] {
        if session.provider == .claude { return try claudeArguments(session, history: history) }
        guard let root = claudePlugins[session.id] else { throw YmuxError.message("Prepare this pi session before attaching") }
        guard FileManager.default.isExecutableFile(atPath: piExecutable) else { throw YmuxError.message(providerProblem(.pi) ?? "Select the installed pi CLI in Settings → Advanced") }
        return try Self.piArguments(executable: piExecutable, session: session, extensionFile: root.appendingPathComponent("ymux.ts"))
    }
    func terminalCLITerminalCommand(_ session: Session) throws -> String {
        let plan = LaunchPlan(arguments: try terminalCLIArguments(session), workingDirectory: session.workspace, environment: [:],
                              unsetting: Self.inheritedSessionVariables, setting: [("TERM", "xterm-256color"), ("COLORTERM", "truecolor")])
        return try shellCommand(for: plan, sessionID: session.id)
    }
    /// Native pi selection is a direct user action. Record it even if the model
    /// is outside ymux's allowlist; do not add it to that list or initiate a switch.
    func recordPiConfiguration(_ index: Int, model: String, effort: String) throws {
        guard !switchingModels.contains(state.sessions[index].id) else { return }
        let parts = model.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard state.sessions[index].provider == .pi, parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
              PiCatalog.thinkingLevels.contains(effort) else { throw YmuxError.message("Pi reported an invalid model or thinking level") }
        let choice = ModelChoice(provider: .pi, model: model, effort: effort)
        guard state.sessions[index].modelChoice != choice else { return }
        let before = state.sessions[index]
        state.sessions[index].modelChoice = choice; state.sessions[index].revision += 1; state.sessions[index].updatedAt = Date()
        do { try persist("pi.native_configuration_changed") } catch { state.sessions[index] = before; throw error }
    }

    /// Pi uses its native steering/follow-up queue.
    @discardableResult
    func queuedTerminalDelivery(_ id: String, text: String, deliverAs: String, human: Bool) async throws -> String? {
        guard let i = state.sessions.firstIndex(where: { $0.id == id && $0.provider == .pi && !$0.archived }) else { throw YmuxError.message("Choose an active Pi session") }
        guard !switchingModels.contains(id), !inFlight.contains(id) else { throw YmuxError.message("Wait for the pending action before delivering a message") }
        let session = state.sessions[i]
        inFlight.insert(id); defer { inFlight.remove(id) }
        let receipt = ActionReceipt(sessionID: id, operation: "turn/" + deliverAs, detail: String(text.prefix(500)))
        state.receipts.append(receipt)
        state.sessions[i].intent = text; state.sessions[i].revision += 1
        func saveDelivery(_ suffix: String) throws {
            try persist("pi.delivery_" + suffix)
        }
        func restoreIntent() {
            guard let i = state.sessions.firstIndex(where: { $0.id == id }) else { return }
            state.sessions[i].intent = session.intent
            state.sessions[i].revision = session.revision
        }
        do { try saveDelivery("requested") } catch {
            state.receipts.removeAll { $0.id == receipt.id }
            restoreIntent()
            throw error
        }
        do {
            var fields = terminalContextFields(session)
            fields["text"] = text; fields["human"] = human; fields["deliverAs"] = deliverAs
            let result = try await claudeCommand(id, operation: "prompt", fields: fields)
            setReceipt(receipt.id, "Accepted"); finishInboxWait(id, reason: "New input received")
            try saveDelivery("accepted")
            let turn = string(object(result["turn"])["id"])
            return turn.isEmpty ? nil : turn
        } catch where error is NothingDelivered {
            restoreIntent()
            setReceipt(receipt.id, "Not delivered"); try? saveDelivery("refused"); throw error
        } catch { setReceipt(receipt.id, "Outcome unknown"); try? saveDelivery("unknown"); throw error }
    }
}
