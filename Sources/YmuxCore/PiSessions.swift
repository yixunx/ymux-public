import Foundation

extension Session {
    var hasPiHistory: Bool { provider == .pi || conversationHistory?.contains(where: { $0.provider == .pi }) == true }
}

extension Coordinator {
    static func piArguments(executable: String, session: Session, extensionFile: URL) throws -> [String] {
        guard let choice = session.modelChoice, choice.provider == .pi, !session.archived else { throw YmuxError.message("Prepare an active pi session before attaching") }
        var args = [executable, "--session-id", session.threadID, "--model", choice.model, "--thinking", choice.effort, "-e", extensionFile.path]
        if session.readOnly { args += ["--tools", "read,grep,find,ls"] }
        return args
    }
    func terminalCLIArguments(_ session: Session, history: ClaudeModeHistory.Reading? = nil) throws -> [String] {
        if session.provider == .agy {
            // Use only the project's registered roots and this discussion's
            // attachment directory. Free-form assignments never grant access.
            var folders = project(for: session).map { [$0.path] + $0.workspaces } ?? []
            if let kind = discussionKind(session.id), let folder = discussionAttachmentDirectory(kind) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                folders.append(folder.path)
            }
            return try Self.agyArguments(executable: agyExecutable, session: session, folders: folders)
        }
        if session.provider == .claude { return try claudeArguments(session, history: history) }
        guard let root = claudePlugins[session.id] else { throw YmuxError.message("Prepare this pi session before attaching") }
        guard FileManager.default.isExecutableFile(atPath: piExecutable) else { throw YmuxError.message(providerProblem(.pi) ?? "Select the installed pi CLI in Settings → Advanced") }
        return try Self.piArguments(executable: piExecutable, session: session, extensionFile: root.appendingPathComponent("ymux.ts"))
    }
    func terminalCLITerminalCommand(_ session: Session) throws -> String {
        guard session.provider != .agy else { throw YmuxError.message("Antigravity needs its embedded terminal and per-session environment.") }
        let plan = LaunchPlan(arguments: try terminalCLIArguments(session), workingDirectory: session.workspace, environment: [:],
                              unsetting: Self.inheritedClaudeSessionVariables, setting: [("TERM", "xterm-256color"), ("COLORTERM", "truecolor")])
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

    /// Pi uses its native queue. Antigravity takes a steer at PreInvocation.
    @discardableResult
    func queuedTerminalDelivery(_ id: String, text: String, deliverAs: String, human: Bool) async throws -> String? {
        guard let i = state.sessions.firstIndex(where: { $0.id == id && [.pi, .agy].contains($0.provider) && !$0.archived }) else { throw YmuxError.message("Choose an active Pi or Antigravity session") }
        guard !switchingModels.contains(id), !inFlight.contains(id) else { throw YmuxError.message("Wait for the pending action before delivering a message") }
        let session = state.sessions[i]
        inFlight.insert(id); defer { inFlight.remove(id) }
        let receipt = ActionReceipt(sessionID: id, operation: "turn/" + deliverAs, detail: String(text.prefix(500)))
        state.receipts.append(receipt)
        state.sessions[i].intent = text; state.sessions[i].revision += 1
        // Keep disk waits out of the agy steer path. Events may arrive during
        // a save. Only undo our own changes and never steer a different turn.
        func saveDelivery(_ suffix: String) async throws {
            let event = session.provider.rawValue + ".delivery_" + suffix
            if session.provider == .agy { try await persistDurably(event) }
            else { try persist(event) }
        }
        func restoreIntent() {
            guard let i = state.sessions.firstIndex(where: { $0.id == id }),
                  session.provider != .agy || (state.sessions[i].intent == text && state.sessions[i].revision == session.revision + 1) else { return }
            state.sessions[i].intent = session.intent
            state.sessions[i].revision = session.revision
        }
        do { try await saveDelivery("requested") } catch {
            state.receipts.removeAll { $0.id == receipt.id }
            restoreIntent()
            throw error
        }
        do {
            if session.provider == .agy {
                guard let current = view.session(id), !current.archived, current.threadID == session.threadID,
                      current.activeTurn != nil, current.activeTurn == session.activeTurn else {
                    throw ClaudeRefused(message: "Antigravity's turn ended before delivery. Send a new message.")
                }
            }
            var fields = terminalContextFields(session)
            fields["text"] = text; fields["human"] = human; fields["deliverAs"] = deliverAs
            let result = try await claudeCommand(id, operation: "prompt", fields: fields)
            setReceipt(receipt.id, "Accepted"); finishInboxWait(id, reason: "New input received")
            try await saveDelivery("accepted")
            let turn = string(object(result["turn"])["id"])
            return turn.isEmpty ? nil : turn
        } catch where error is NothingDelivered {
            restoreIntent()
            setReceipt(receipt.id, "Not delivered"); try? await saveDelivery("refused"); throw error
        } catch { setReceipt(receipt.id, "Outcome unknown"); try? await saveDelivery("unknown"); throw error }
    }
}
