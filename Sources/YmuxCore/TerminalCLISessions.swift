#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import YmuxPrompts

/// Claude never connected, so nothing queued for it was delivered.
struct ClaudeNotConnected: LocalizedError, NothingDelivered {
    let message: String
    /// The CLI process ended, rather than not connecting in time.
    var exited = false
    var errorDescription: String? { message }
}
/// A dialog Claude Code shows before it loads ymux's plugin, as its terminal shows it (#405): the
/// workspace trust question or the login method choice of Claude Code 2.1.332. Its screen moves the
/// cursor instead of writing spaces, so text is compared without whitespace, near the screen's end.
enum ClaudeStartDialog: Equatable {
    case trust, login
    static func seen(on screen: String?) -> ClaudeStartDialog? {
        guard let screen else { return nil }
        let text = String(screen.suffix(4000)).lowercased().filter { !$0.isWhitespace }
        if ["yes,itrustthisfolder", "doyoutrustthefilesinthisfolder"].contains(where: text.contains) { return .trust }
        if ["selectloginmethod", "pastecodehere"].contains(where: text.contains) { return .login }
        return nil
    }
    func message(_ s: Session) -> String {
        switch self {
        case .trust: return "\(s.provider.title) is asking in \(s.title)'s terminal whether to trust this folder. Answer it there to continue."
        case .login: return "\(s.provider.title) is asking in \(s.title)'s terminal to log in. Log in there to continue."
        }
    }
}
/// The plugin answered that it didn't carry out a command, for example because
/// Claude was busy, or ymux couldn't stop the turn it was going to replace.
struct ClaudeRefused: LocalizedError, NothingDelivered {
    let message: String
    var errorDescription: String? { message }
}

/// CLI flags supported by the installed Claude Code binary for stable system prompt injection.
struct ClaudeCLICapabilities: Equatable, Sendable {
    var appendSystemPromptFile: Bool
    var systemPromptSnapshot: Bool
    static let modern = Self(appendSystemPromptFile: true, systemPromptSnapshot: true)

    private struct CacheKey: Hashable {
        var path: String
        var size: UInt64
        var mtime: TimeInterval
    }
    private static let lock = NSLock()
    private nonisolated(unsafe) static var cache: [CacheKey: ClaudeCLICapabilities] = [:]

    private static func key(for executable: String) -> CacheKey {
        let attrs = try? FileManager.default.attributesOfItem(atPath: executable)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return CacheKey(path: executable, size: size, mtime: mtime)
    }

    static func cached(executable: String) -> ClaudeCLICapabilities? {
        let k = key(for: executable)
        lock.lock(); defer { lock.unlock() }
        return cache[k]
    }

    static func clearCache() {
        lock.lock(); defer { lock.unlock() }
        cache.removeAll()
    }

    static func parseHelp(_ helpOutput: String) -> ClaudeCLICapabilities {
        guard helpOutput.contains("--append-system-prompt") else { return .modern }
        let supportsFile = helpOutput.contains("--append-system-prompt-file") || helpOutput.contains("--append-system-prompt[-file]")
        let supportsSnapshot = helpOutput.contains("--system-prompt-snapshot")
        return Self(appendSystemPromptFile: supportsFile, systemPromptSnapshot: supportsSnapshot)
    }

    @discardableResult
    static func detect(executable: String, environment: [String: String]) -> ClaudeCLICapabilities {
        let k = key(for: executable)
        lock.lock()
        if let hit = cache[k] { lock.unlock(); return hit }
        lock.unlock()
        let detected: ClaudeCLICapabilities
        if let output = try? PiCatalog.query(executable: executable, arguments: ["--help"], environment: environment, cli: "claude", timeout: 5) {
            detected = parseHelp(output)
        } else {
            detected = .modern
        }
        lock.lock()
        cache[k] = detected
        lock.unlock()
        return detected
    }
}

extension Coordinator {
    func detachCodexTerminals() {
        for session in state.sessions where session.provider == .codex { terminals?.stop(session.id) }
    }
    /// A close tears down the binding while transport startup or CLI discovery can
    /// still be awaiting a reply. Never install it again or wait on a closed terminal.
    func checkTerminalSession(_ session: Session) throws {
        guard let current = view.session(session.id), !current.archived, !current.isHistoryOnly, current.provider == session.provider else {
            throw ClaudeNotConnected(message: "This terminal session is no longer active.")
        }
    }
    func prepareTerminalCLI(_ session: Session) async throws {
        guard !session.isHistoryOnly else { throw YmuxError.message("Migrated sessions are history-only") }
        _ = try await ensureTransportRunning()
        try checkTerminalSession(session)
        if claudePlugins[session.id] == nil {
            if session.provider == .pi {
                if let problem = providerProblem(.pi) { throw YmuxError.message(problem) }
                let executable = piExecutable, environment = await loadTerminalEnvironment()
                _ = try await Task.detached { try PiCatalog.version(executable: executable, environment: environment) }.value
                try checkTerminalSession(session)
                // Version discovery yields. Restore and a selected terminal can prepare
                // together; never replace the nonce of the extension the first one launched.
                if claudePlugins[session.id] == nil {
                    claudePlugins[session.id] = try claudeTransport!.installPiExtension(session: session, directory: directory)
                }
            } else {
                claudePlugins[session.id] = try claudeTransport!.installPlugin(session: session, directory: directory)
            }
        }
    }
    /// The `zsh -f` command line that starts this session's Claude (`claudeArguments`
    /// as a `LaunchPlan` script); the environment goes to the terminal separately.
    func claudeTerminalCommand(_ session: Session) throws -> String {
        let plan = LaunchPlan(arguments: try claudeArguments(session), workingDirectory: session.workspace, environment: [:],
                              unsetting: Self.inheritedSessionVariables, setting: [("TERM", "xterm-256color"), ("COLORTERM", "truecolor")])
        return try shellCommand(for: plan, sessionID: session.id)
    }
    /// The Claude Code command line for this session: its plugin, its conversation
    /// (resumed once it has any) and model. Before a first prompt it may replace the
    /// conversation ID, which Claude refuses to reuse once its process has started.
    func claudeArguments(_ session: Session, history: ClaudeModeHistory.Reading? = nil) throws -> [String] {
        guard let plugin = claudePlugins[session.id], let choice = session.modelChoice, !session.archived else { throw YmuxError.message("Prepare this Claude session before attaching") }
        guard FileManager.default.isExecutableFile(atPath: claudeExecutable) else { throw YmuxError.message("Select the installed Claude Code CLI in Settings") }
        var session = session
        var persisted = claudeConversationPersisted(session)
        // Claude records a conversation as soon as its terminal starts, before
        // any prompt, and then refuses `--session-id` for it ("already in use").
        if !persisted, let native = claudeNativeTranscript(session.threadID) {
            if Self.claudeTranscriptHasConversation(native) { persisted = true } else if let i = state.sessions.firstIndex(where: { $0.id == session.id }) {
                // Nothing was said in it, so a new conversation loses nothing.
                session.threadID = UUID().uuidString.lowercased()
                state.sessions[i].threadID = session.threadID; state.sessions[i].threadStartedAt = Date()
                try persist("claude.thread_replaced")
            }
        }
        // Without a terminal, ymux speaks Claude Code's own protocol and needs no plugin (HeadlessClaude.swift).
        let interface = session.headless == true
            ? ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio"]
            : ["--plugin-dir", plugin.path]
        var args = [claudeExecutable] + interface + [persisted ? "--resume" : "--session-id", session.threadID, "--model", choice.model]
        if !choice.effort.isEmpty { args += ["--effort", choice.effort] }
        // A resumed conversation keeps the permission mode it had; a new one starts in the settings' (#390).
        if persisted, let mode = claudePermissionModeToRestore(session, history: history) { args += ["--permission-mode", mode] }
        // A read-only Claude session has only inspection tools. In particular,
        // no shell or execution tool can bypass that restriction.
        if session.readOnly { args += ["--tools", "Read,Glob,Grep", "--strict-mcp-config", "--mcp-config", "{\"mcpServers\":{}}"] }
        // The goal manager's and quick chat's attachments are in ymux's data folder, outside their
        // project (#325): without this Claude Code asks before reading each one. Only that folder.
        // --add-dir asks for trust on every launch in 2.1.326; settings avoids that prompt (#338).
        if let kind = discussionKind(session.id), let folder = discussionAttachmentDirectory(kind) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            args += ["--settings", try Self.claudeSettings(additionalDirectories: [folder.path])]
        }
        // Stable application context travels in Claude Code's system prompt rather than in user
        // messages (#522). `--system-prompt-snapshot off` ensures `--resume` picks up updated
        // instructions after an idle graceful restart while preserving prompt caching when unchanged.
        let context = terminalContext(session)
        let digest = context.text.isEmpty ? nil : Self.contextDigest(context.text)
        if !context.text.isEmpty {
            let caps = claudeCapabilitiesOverride ?? ClaudeCLICapabilities.cached(executable: claudeExecutable) ?? .modern
            if caps.appendSystemPromptFile {
                let promptFile = try Self.writeClaudeSystemPromptFile(context.text, in: plugin)
                args += ["--append-system-prompt-file", promptFile.path]
            } else {
                args += ["--append-system-prompt", context.text]
            }
            if caps.systemPromptSnapshot {
                args += ["--system-prompt-snapshot", "off"]
            }
        }
        claudeLaunchedSystemPrompt[session.id] = (
            binding: plugin.lastPathComponent,
            threadID: session.threadID,
            digest: digest,
            bytes: context.text.utf8.count,
            parts: context.parts
        )
        // A ymux started from inside Claude Code (for example `open` run by an agent)
        // passes that session's identity on; a lead that inherits it doesn't save its
        // transcript and can't be resumed, so the plan unsets those variables.
        // Configuration variables stay.
        return args
    }
    /// Writes a Claude Code `--append-system-prompt-file` payload inside the private connection
    /// folder (`0700` dir, `0600` file), never inside a user workspace or git repository.
    static func writeClaudeSystemPromptFile(_ text: String, in connectionDirectory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: connectionDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = connectionDirectory.appendingPathComponent("system-prompt.txt")
        try text.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }
    /// Build the single settings value used by both Mac and headless Claude launches.
    /// Keep future launch settings here too: repeated --settings values can override one another.
    /// JSON serialization preserves paths containing quotes, backslashes or newlines (#338).
    static func claudeSettings(_ settings: Object = [:], additionalDirectories: [String]) throws -> String {
        var settings = settings
        var permissions = object(settings["permissions"])
        var directories = permissions["additionalDirectories"] as? [String] ?? []
        for directory in additionalDirectories where !directories.contains(directory) { directories.append(directory) }
        permissions["additionalDirectories"] = directories
        settings["permissions"] = permissions
        return String(decoding: try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys]), as: UTF8.self)
    }
    /// Variables Claude Code sets for its own session and child processes.
    nonisolated static let inheritedClaudeSessionVariables = ["CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_ENTRYPOINT",
        "CLAUDE_CODE_EXECPATH", "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_PID", "CLAUDE_EFFORT"]
    nonisolated static let inheritedSessionVariables = inheritedClaudeSessionVariables + [
        "YMUX_AGY_CONNECTION", "YMUX_AGY_HELPER", "YMUX_AGY_SETTINGS", "YMUX_AGY_TUI_PID"
    ]
    /// Whether this Claude session already has a saved conversation that `--resume` will look up.
    func claudeConversationPersisted(_ session: Session) -> Bool {
        if session.reportedTurnID != nil { return true }
        let snapshot = directory.appendingPathComponent("claude/\(session.id)/transcript.json")
        let saved = (try? Data(contentsOf: snapshot)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? Object } ?? [:]
        return string(saved["threadId"]) == session.threadID && !(saved["messages"] as? [Object] ?? []).isEmpty
    }
    /// Whether Claude Code exited because the conversation it was asked to `--resume` no longer exists.
    nonisolated static func isClaudeConversationMissing(output: String) -> Bool {
        output.localizedCaseInsensitiveContains("No conversation found with session ID")
    }
    /// Records that a Claude session's saved native conversation is gone so ymux stops trying
    /// to `--resume` it on launch and reconciliation. Clears any stale `activeTurn` on a finished
    /// goal so it settles permanently instead of failing recovery on every launch.
    @discardableResult func noteClaudeConversationLost(_ id: String) -> String {
        guard let i = state.sessions.firstIndex(where: { $0.id == id && $0.provider == .claude }) else {
            return "Claude Code's saved conversation is gone, so this agent can't be resumed."
        }
        let s = state.sessions[i]
        let message = claudeConversationGoneMessage(s)
        lostConversationIDs.insert(id)
        if isOnFinishedGoal(s) {
            claudeStartProblems[id] = nil
            if state.sessions[i].activeTurn != nil || state.sessions[i].activity != "Idle" || state.sessions[i].lastOutcome != message {
                state.sessions[i].activeTurn = nil
                state.sessions[i].activity = "Idle"
                state.sessions[i].lastOutcome = message
                try? persist("claude.conversation_lost")
            }
            return message
        }
        claudeStartProblems[id] = message
        if state.sessions[i].activeTurn != nil || state.sessions[i].activity != "Unknown" || state.sessions[i].lastOutcome != message {
            state.sessions[i].activeTurn = nil
            state.sessions[i].activity = "Unknown"
            state.sessions[i].lastOutcome = message
            try? persist("claude.conversation_lost")
        }
        return message
    }
    func claudeNativeTranscript(_ threadID: String) -> URL? {
        guard !threadID.isEmpty, let folders = try? FileManager.default.contentsOfDirectory(at: claudeProjectsDirectory, includingPropertiesForKeys: nil) else { return nil }
        return folders.lazy.map { $0.appendingPathComponent(threadID + ".jsonl") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
    /// Whether a Claude Code transcript holds any message, not just startup metadata.
    nonisolated static func claudeTranscriptHasConversation(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return true }
        return text.split(separator: "\n").contains { line in
            let type = (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? Object).map { string($0["type"]) }
            return type == "user" || type == "assistant"
        }
    }
    func ensureTerminalCLI(_ id: String, timeout: TimeInterval? = nil) async throws {
        let timeout = timeout ?? terminalConnectTimeout
        guard let s = state.sessions.first(where: { $0.id == id }), s.provider.terminalHosted, !s.archived else { throw YmuxError.message("Choose an active terminal-hosted session") }
        if claudeReady.contains(id), Date().timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10 { claudeStartProblems[id] = nil; return }
        func startFailed(_ error: Error) throws -> Never {
            try checkTerminalSession(s)
            claudeStartProblems[id] = error.localizedDescription
            throw ClaudeNotConnected(message: error.localizedDescription)
        }
        do { try await prepareTerminalCLI(s) } catch { try startFailed(error) }
        guard let terminals else { throw YmuxError.message("\(s.provider.title) needs its interactive terminal to connect") }
        claudeLaunchFailures[id] = nil
        do { try await terminals.launch(s, plan: { [unowned self] in try await self.terminalCLILaunchPlan(id) }) }
        catch let error as CannotWake { throw error }
        catch { try startFailed(error) }
        let start = Date(), deadline = start.addingTimeInterval(timeout)
        while true {
            try checkTerminalSession(s)
            guard Date() < deadline else { break }
            if claudeReady.contains(id), Date().timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10 { claudeStartProblems[id] = nil; claudeNotConnected.remove(id); return }
            if let failure = claudeLaunchFailures.removeValue(forKey: id) {
                if s.provider == .claude, !s.isHibernated, Self.isClaudeConversationMissing(output: failure) {
                    parkingTerminals.insert(id)
                    terminals.stop(id)
                    parkingTerminals.remove(id)
                    throw CannotWake(message: noteClaudeConversationLost(id))
                }
                claudeStartProblems[id] = nil
                throw ClaudeNotConnected(message: failure, exited: true)
            }
            // Normally it connects within a few seconds. Login or workspace trust is named only once its
            // terminal shows that dialog (#405): a guess sent people to the wrong fix.
            if Date().timeIntervalSince(start) > 8, let dialog = ClaudeStartDialog.seen(on: terminals.screenText(id)) {
                let message = dialog.message(s)
                if claudeStartProblems[id] != message { claudeStartProblems[id] = message }
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if let dialog = ClaudeStartDialog.seen(on: terminals.screenText(id)) { claudeStartProblems[id] = dialog.message(s); throw ClaudeNotConnected(message: dialog.message(s)) }
        // Its process runs on and nothing reaches it: only a restart helps (#405), which the watchdog
        // does by itself (#406), so the goal asks nothing of the user.
        claudeNotConnected.insert(id)
        throw ClaudeNotConnected(message: Self.notConnectedMessage(s))
    }
    /// Why a start failed when its Claude Code started but didn't connect (#405).
    static func notConnectedMessage(_ s: Session) -> String {
        s.coordinatorGoalID != nil
            ? "The lead agent's \(s.provider.title) started but didn't connect to ymux, so nothing ymux sends can reach it; the messages for it stay pending. Restart lead to start it again."
            : "\(s.provider.title) started for \(s.title) but didn't connect to ymux, so nothing ymux sends can reach it; what's waiting for it stays pending. Type /exit in its terminal to end it, and ymux starts it again when there's work for it."
    }
    static func claudeLaunchFailure(status: UInt32?, output: String) -> String {
        // The terminal runs Claude through login and zsh, which can report 0 when
        // Claude failed, so only a nonzero status is informative.
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("Last login:") }
        let tail = lines.suffix(12).joined(separator: "\n")
        return "Claude Code exited before connecting to ymux" + (status.flatMap { $0 == 0 ? nil : " (exit status \($0))" } ?? "") + (tail.isEmpty ? "." : ". Last terminal output:\n" + String(tail.suffix(2000)))
    }
    func refreshTerminalCLI(_ session: Session) async throws -> Object {
        try await ensureTerminalCLI(session.id)
        guard let current = state.sessions.first(where: { $0.id == session.id }) else { return [:] }
        // The plugin reports every turn's end (and `ready` settles a turn the
        // previous process never finished), so the saved status is Claude's own.
        var turns: [Object] = []
        if let turn = current.reportedTurnID, let status = current.reportedTurnStatus { turns.append(["id": turn, "status": status]) }
        if let active = current.activeTurn { turns.append(["id": active, "status": "inProgress"]) }
        return ["thread": ["id": current.threadID, "status": ["type": current.activeTurn == nil ? "idle" : "active"], "turns": turns]]
    }
    /// Binds the session to the conversation Claude switched to, keeping the old one in history.
    func followClaudeThread(_ index: Int, to thread: String) {
        let session = state.sessions[index]
        state.sessions[index].previousThreadIDs = (session.previousThreadIDs ?? []) + [session.threadID]
        state.sessions[index].threadID = thread; state.sessions[index].threadStartedAt = Date(); state.sessions[index].reportedTurnID = nil
        state.sessions[index].handoffContext = nil
    }
    static func contextDigest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    func claudeContext(_ session: Session) -> String { terminalContext(session).text }

    func terminalContext(_ session: Session) -> (text: String, parts: ApplicationContextParts?) {
        // The handoff is set before the conversation's first prompt (a model change, or a goal's move to
        // this host, which starts with no record of what the conversation holds), so it doesn't change here.
        let text = currentInstructions(session)
            + (session.provider == .pi ? "\n\n" + Prompt.pi.text() : "")
            + (session.provider == .agy ? "\n\n" + Prompt.agy.text() : "")
            + (session.handoffContext.map { "\n\n" + $0 } ?? "")
        return (text, observesApplicationContext(session) ? applicationContextParts(session) : nil)
    }

    func terminalContextFields(_ session: Session) -> Object {
        var fields: Object = [:]
        // Pi's extension applies stable context via `before_agent_start` (system prompt sections);
        // Claude Code receives stable context via `--append-system-prompt-file` at launch/restart (#522).
        if session.provider == .pi {
            fields.merge(piSystemContextFields(session, reportedDigest: nil)) { _, new in new }
        }
        // Per-prompt transient context (e.g. goal manager waiting inbox) stays on the turn so it
        // never churns the system prompt prefix cache (#464, #522).
        let notes = [managerInboxPrompt(session), otherManagerContext(session)].compactMap { $0 }
        if !notes.isEmpty { fields["promptContext"] = notes.joined(separator: "\n\n") }
        return fields
    }
    func piSystemContextFields(_ session: Session, reportedDigest: String?) -> Object {
        let context = terminalContext(session)
        let digest = context.text.isEmpty ? "" : Self.contextDigest(context.text)
        guard reportedDigest != digest else { return [:] }
        var fields: Object = ["context": context.text, "contextDigest": digest]
        if let parts = context.parts, let data = try? JSONEncoder().encode(parts) {
            fields["contextParts"] = String(decoding: data, as: UTF8.self)
        }
        return fields
    }
    func piToolCatalog(_ session: Session, reported: String?) -> Object {
        let tools = Self.dynamicTools(for: session, localTasks: offersLocalTasks)
        let data = (try? JSONSerialization.data(withJSONObject: tools, options: [.sortedKeys])) ?? Data()
        let revision = Self.contextDigest(String(decoding: data, as: UTF8.self))
        return reported == revision ? [:] : ["toolRevision": revision, "tools": tools]
    }
    func claudeConfiguration(_ session: Session) -> Object {
        ["model": session.modelChoice?.model ?? "", "effort": session.modelChoice?.effort ?? ""]
    }
    func terminalCLIRequest(_ id: String, operation: String, body: Object) async throws -> Object {
        perfCounters.count("terminalCLIRequest")
        // By ID from the state's index: each running agent polls several times a second (#485).
        guard let at = stateCaches.sessionPositions(state.sessions)[id], case let before = state.sessions[at],
              !before.archived, before.provider.terminalHosted else {
            throw YmuxError.message("This terminal CLI connection is no longer active")
        }
        let binding = string(body["binding"]), thread = string(body["threadId"])
        guard binding == claudePlugins[id]?.lastPathComponent else { throw YmuxError.message("This \(before.provider.title) terminal belongs to an earlier connection") }
        let compactedAt: Double?
        if before.provider == .claude, thread == before.threadID, ["ready", "prompt", "context-check"].contains(operation) {
            compactedAt = await refreshClaudeCompaction(before)
        } else { compactedAt = nil }
        guard binding == claudePlugins[id]?.lastPathComponent, let index = stateCaches.sessionPositions(state.sessions)[id],
              case let current = state.sessions[index], !current.archived, current.provider == before.provider, current.threadID == before.threadID else {
            throw YmuxError.message("This terminal CLI connection is no longer active")
        }
        if ["poll", "next-step-mail", "result"].contains(operation), confirmClaudeInput(index, body) {
            do { try persist("claude.input_received") }
            catch { state.sessions[index] = current; throw error }
        }
        var session = state.sessions[index]
        claudeHeartbeats[id] = Date()
        if body["starting"] as? Bool == true { noteClaudeTurnStarting(id) }
        switch operation {
        case "ready":
            if session.provider == .pi, !session.isHibernated, string(body["threadId"]) != session.threadID,
               ["new", "resume", "fork"].contains(string(body["reason"])), !string(body["threadId"]).isEmpty {
                followClaudeThread(index, to: string(body["threadId"]))
                state.sessions[index].piSessionFile = nil
                forgetContext(index); state.sessions[index].claudeHeldContext = nil
                if string(body["reason"]) == "new", hasDiscussion(id) { clearSessionDiscussion(session) }
            }
            guard string(body["threadId"]) == state.sessions[index].threadID else { throw YmuxError.message("\(session.provider.title) opened a different conversation; reconnect this session") }
            if session.provider == .pi, !string(body["model"]).isEmpty, !string(body["effort"]).isEmpty {
                try recordPiConfiguration(index, model: string(body["model"]), effort: string(body["effort"]))
            }
            if session.provider == .pi, let file = body["sessionFile"] as? String, file.hasPrefix("/") { state.sessions[index].piSessionFile = file }
            session = state.sessions[index]
            // Reloaded within its process, the plugin has forgotten what it followed there.
            let reloaded = claudeReady.contains(id)
            claudeReady.insert(id); claudeBackgroundTasks[id] = nil; claudeBackgroundTaskIDs[id] = nil; claudeQueued[id] = nil; claudeSkippedHooks[id] = nil; claudeWorkReports[id] = nil; claudePluginFeatures[id] = nil; clearClaudeTurnStarting(id); forgetClaudeDialogs(id)
            claudePluginFeatures[id] = Set(body["features"] as? [String] ?? [])
            hibernationRecheck(id)
            let turnEnds = session.provider == .claude ? recoverClaudeTurnEnds(index) : []
            if let interrupted = state.sessions[index].activeTurn { returnLostTurn(id, turnID: interrupted); observe("turn/completed", ["threadId": session.threadID, "turn": ["id": interrupted, "status": "interrupted", "items": []]]) }
            state.sessions[index].activity = "Idle"; state.sessions[index].activeTurn = nil
            // What the last process's end left isn't true of this one (#391).
            if state.sessions[index].lastOutcome.hasSuffix(Self.disconnectedOutcomeSuffix) { state.sessions[index].lastOutcome = "" }
            // A woken agent counts as connected at its plugin's first heartbeat, which comes only once this
            // answer reached it (#405). Answered after the plugin gave up (a Mac asleep in between), it never does.
            if state.sessions[index].isHibernated {
                claudeAwaitingHeartbeat.insert(id)
                logHibernation(id, "its plugin said it's ready; waiting for its first heartbeat")
            } else { noteConnected(index) }
            try persist("claude.connected")
            for file in turnEnds { try? FileManager.default.removeItem(at: file) }
            // Claude registers these tools again at every connect (R23-8).
            state.sessions[index].reviewToolRevision = Self.reviewToolRevision
            var response: Object = ["configuration": claudeConfiguration(session), "tools": Self.dynamicTools(for: session, localTasks: offersLocalTasks)]
            let context = terminalContext(session)
            let desiredDigest = context.text.isEmpty ? nil : Self.contextDigest(context.text)
            if session.provider == .pi {
                response.merge(piToolCatalog(session, reported: nil)) { _, new in new }
                response.merge(piSystemContextFields(session, reportedDigest: nil)) { _, new in new }
                if let digest = desiredDigest, session.claudeHeldContext == HeldContext(threadID: session.threadID, digest: digest) {
                    response["appliedContextDigest"] = digest
                    if session.contextHistory?.held.threadID != session.threadID {
                        noteApplicationContext(index, threadID: session.threadID,
                            sent: .init(digest: digest, parts: context.parts, bytes: context.text.utf8.count),
                            turnID: nil, viaTurn: false, didSend: false)
                    }
                }
            }
            if session.provider == .claude {
                if !reloaded, let work = claudeWorkForNewProcess(session) { response["work"] = work }
                if reloaded { response["reloaded"] = true }
                // So it still notices when one of them runs (#477).
                response["deniedCalls"] = (session.deniedCalls ?? []).filter { $0.threadID == session.threadID }.map(\.call)
                if let launched = claudeLaunchedSystemPrompt[id], launched.binding == binding, launched.threadID == session.threadID {
                    claudeAppliedSystemPromptDigests[id] = launched.digest
                    if let digest = launched.digest {
                        let previous = state.sessions[index].claudeHeldContext
                        let changed = previous?.threadID == session.threadID && previous?.digest != digest
                        state.sessions[index].claudeHeldContext = HeldContext(threadID: session.threadID, digest: digest)
                        noteApplicationContext(
                            index,
                            threadID: session.threadID,
                            sent: .init(digest: digest, parts: launched.parts, bytes: launched.bytes),
                            turnID: nil,
                            viaTurn: false,
                            didSend: changed
                        )
                        saveUI()
                    } else if state.sessions[index].claudeHeldContext != nil {
                        state.sessions[index].claudeHeldContext = nil
                        saveUI()
                    }
                } else {
                    // Direct plugin/fixture connection without `claudeArguments`: treat the session's
                    // recorded held digest (or current digest if untracked) as what the running process holds.
                    let activeDigest = session.claudeHeldContext?.threadID == session.threadID
                        ? session.claudeHeldContext?.digest
                        : desiredDigest
                    claudeAppliedSystemPromptDigests[id] = activeDigest
                    if let digest = activeDigest, session.contextHistory?.held.threadID != session.threadID {
                        noteApplicationContext(
                            index,
                            threadID: session.threadID,
                            sent: .init(digest: digest, parts: context.parts, bytes: context.text.utf8.count),
                            turnID: nil,
                            viaTurn: false,
                            didSend: false
                        )
                    }
                }
            }
            return response
        case "context-check":
            guard session.provider == .claude, thread == session.threadID else { return [:] }
            return compactedAt.map { ["compactedAt": $0] } ?? [:]
        case "context":
            if session.provider == .claude {
                if body["compacted"] as? Bool == true || body["text"] is NSNull {
                    if let started = body["compactStartedAt"] as? Double, let finished = body["compactedAt"] as? Double {
                        noteClaudeCompactionHook(index, threadID: thread, started: started, finished: finished)
                    } else {
                        forgetDeliveredContext(threadID: thread)
                        if thread == session.threadID { forgetContext(index) }
                    }
                    return [:]
                }
            }
            if session.provider == .pi, body["compacted"] as? Bool == true || body["text"] is NSNull {
                // Pi's structured system prompt sections survive compaction; only per-conversation
                // delivered reads and seen markers reset (#522).
                forgetDeliveredContext(threadID: thread)
                if thread == session.threadID { forgetContext(index) }
                return [:]
            }
            if let text = body["text"] as? String {
                let received = HeldContext(threadID: thread, digest: Self.contextDigest(text))
                let receipt = (body["receipt"] as? String).map { "\(string(body["binding"])):\($0)" }
                if receipt != nil || session.claudeHeldContext != received {
                    let offered = (body["contextParts"] as? String).flatMap {
                        try? JSONDecoder().decode(ApplicationContextParts.self, from: Data($0.utf8))
                    }
                    let parts = offered ?? {
                        let current = terminalContext(session)
                        return current.text == text ? current.parts : nil
                    }()
                    let sentAt = (body["sentAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
                    noteApplicationContext(index, threadID: thread, sent: .init(digest: received.digest, parts: parts, bytes: text.utf8.count),
                                           turnID: body["turnId"] as? String, receipt: receipt, viaTurn: false, now: sentAt)
                }
                if state.sessions[index].claudeHeldContext != received { state.sessions[index].claudeHeldContext = received; saveUI() }
            }
            return [:]
        case "checkpoint-start", "checkpoint-chunk", "checkpoint-finish":
            return try receiveClaudeCheckpoint(session, operation: operation, body: body)
        case "configuration": return ["configuration": claudeConfiguration(session)]
        case "pi-configuration":
            guard session.provider == .pi else { throw YmuxError.message("Unsupported operation") }
            guard string(body["threadId"]) == session.threadID else { return [:] }
            try recordPiConfiguration(index, model: string(body["model"]), effort: string(body["effort"]))
            return [:]
        case "poll":
            // Its plugin had ymux's answer to `ready`: the woken agent is connected (#405).
            if claudeAwaitingHeartbeat.remove(id) != nil { noteConnected(index); try persist("claude.awake") }
            if session.provider == .pi, string(body["threadId"]) == session.threadID, !string(body["model"]).isEmpty {
                // The heartbeat repairs a model event missed during a transport outage.
                try recordPiConfiguration(index, model: string(body["model"]), effort: string(body["effort"]))
            }
            if session.provider == .pi, body["idle"] as? Bool == true, state.sessions[index].activeTurn == nil, state.sessions[index].activity == "Unknown", state.sessions[index].lastOutcome.hasPrefix("Pi model change outcome unknown"), !switchingModels.contains(id) {
                state.sessions[index].activity = "Idle"; saveUI()
            }
            // A failed or timed-out dispatch can't hide the turn the plugin says is running (#378).
            if session.provider == .claude, let turn = session.activeTurn, !turn.isEmpty, string(body["turnId"]) == turn, state.sessions[index].activity == "Unknown" {
                state.sessions[index].activity = "Running"; saveUI()
            }
            if session.provider == .claude { noteSettledClaudeWork(index, body); recoverConfirmedIdle(index, body: body) }
            if let output = body["output"] as? String, session.activeTurn != nil, !output.isEmpty { streamOutput(index, output) }
            var response: Object = ["configuration": claudeConfiguration(session)]
            if session.provider == .pi {
                response.merge(piToolCatalog(state.sessions[index], reported: body["toolRevision"] as? String)) { _, new in new }
                response.merge(piSystemContextFields(state.sessions[index], reportedDigest: body["contextDigest"] as? String)) { _, new in new }
            }
            if let command = claudeCommands[id]?.first { response["command"] = command }
            return response
        case "ack":
            let commandID = string(body["id"])
            if claudeCommands[id]?.contains(where: { string($0["id"]) == commandID }) == true {
                claudeAcknowledgements[commandID] = body
                claudeCommands[id]?.removeAll { string($0["id"]) == commandID }
            }
            return [:]
        case "prompt":
            // Only the person's prompts are their messages and instructions (#381). Claude Code's own
            // aren't refused either: it doesn't send a dropped notification again.
            let person = PromptAuthor.isPerson(origin: body["origin"], isMeta: body["isMeta"] as? Bool == true)
            if person {
                guard !switchingModels.contains(id), !inFlight.contains(id) else { throw YmuxError.message("Wait for the pending dispatch or model change to finish") }
                try validateGoalSessionProject(session)
            }
            let thread = string(body["threadId"])
            if thread != session.threadID {
                let settled = session.activeTurn == nil && !inFlight.contains(id) && !switchingModels.contains(id) && !thread.isEmpty
                guard settled || !person else { throw YmuxError.message("Settle the current conversation before switching it in Claude") }
                // Its turn's own events follow the conversation when this can't.
                if settled { followClaudeThread(index, to: thread); if !person { try persist("claude.thread") } }
            }
            // A message that starts a turn leaves the queue without a record of its own (#378).
            if body["pending"] as? Int == 0 { claudeQueued[id] = nil }
            if person {
                let text = string(body["text"])
                if text != state.sessions[index].intent { state.sessions[index].intent = text; state.sessions[index].revision += 1 }
                // A prompt typed in the goal manager's or quick chat's terminal (#280, #303); ymux's own prompts don't come here.
                recordDiscussionUserMessage(id, text: text, typed: true)
            }
            // Any prompt that reaches the model means its wait is over; keeping one could only leave it hanging.
            finishInboxWait(id, reason: person ? "New input received" : "Claude Code delivered a message to you")
            if person { try persist("claude.prompt") }
            var response = terminalContextFields(state.sessions[index])
            response["compactedAt"] = compactedAt
            response["configuration"] = claudeConfiguration(session)
            return response
        case "event":
            var session = session
            let turn = string(body["turnId"]), thread = string(body["threadId"])
            // After `/clear`, a prompt ymux submitted runs in Claude's new
            // conversation; no typed prompt reports it, so its turn events do.
            if !thread.isEmpty, thread != session.threadID, !(session.previousThreadIDs ?? []).contains(thread),
               ["started", "completed"].contains(string(body["kind"])) {
                followClaudeThread(index, to: thread); session = state.sessions[index]
                try persist("claude.thread")
            }
            if ["started", "completed"].contains(string(body["kind"])) { hibernationRecheck(id) }
            switch string(body["kind"]) {
            case "started":
                clearClaudeTurnStarting(id)
                if session.claudePermissionMode != nil { state.sessions[index].claudePermissionMode = nil }
                // A typed message that starts a turn leaves the queue without a record of its own (#381).
                if body["pending"] as? Int == 0 { claudeQueued[id] = nil }
                let row = string(body["row"])
                if session.provider == .claude { state.sessions[index].claudeTurnPrompt = row.isEmpty ? nil : ClaudeTurnPrompt(turnID: turn, row: row) }
                // The plugin names what started a turn that the person didn't (#381).
                let starter = string(body["startedBy"]), selfStarted = !starter.isEmpty && !PromptAuthor.personOrigins.contains(starter)
                observe("turn/started", ["threadId": session.threadID, "turn": ["id": turn, "selfStarted": selfStarted] as Object])
                if selfStarted { noteDiscussionTurnTrigger(id, trigger: PromptAuthor.trigger(starter)) }
            case "completed":
                // Once this is saved, its file isn't needed (#384), nor is one a slow write left for the turn before.
                recordTerminalTurnEnd(index, body)
                if session.provider == .claude { discardClaudeTurnEnds(id, turns: [turn, string(body["previous"])]) }
            case "ended":
                if string(body["reason"]) == "clear" {
                    // Only a completed /clear from this binding can name the new
                    // conversation. Polls and checkpoints never change ownership.
                    if session.provider == .claude, body["nextThreadId"] != nil {
                        let next = string(body["nextThreadId"])
                        guard thread == session.threadID, session.activeTurn == nil, !next.isEmpty,
                              !state.sessions.contains(where: { $0.threadID == next || $0.previousThreadIDs?.contains(next) == true }) else {
                            throw YmuxError.message("Claude clear does not match this conversation")
                        }
                        followClaudeThread(index, to: next)
                        // A Quick Chat handoff includes the last question and answer
                        // even if the new conversation hasn't had a turn yet.
                        if session.isQuickChat {
                            state.sessions[index].intent = ""; state.sessions[index].latestOutput = ""
                            state.sessions[index].lastOutcome = ""
                        }
                        if !hasDiscussion(id) { try persist("claude.thread") }
                    }
                    if hasDiscussion(id) { clearSessionDiscussion(session); try persist("discussion.cleared") }
                }
                if !["clear", "resume", "new", "fork", "reload"].contains(string(body["reason"])) { claudeTerminalExited(id) }
            default: break
            }
            return [:]
        case "background":
            guard session.provider == .claude else { throw YmuxError.message("Pi has no native background-task reports") }
            guard string(body["threadId"]) == session.threadID else { return [:] }
            let tasks = (body["tasks"] as? [Any] ?? []).map { String(describing: $0) }
            let ids = (body["taskIds"] as? [Any] ?? []).map { String(describing: $0) }
            if (claudeBackgroundTasks[id] ?? []) != tasks { claudeBackgroundTasks[id] = tasks.isEmpty ? nil : tasks }
            claudeBackgroundTaskIDs[id] = tasks.isEmpty ? nil : tasks.indices.map { ids.indices.contains($0) ? ids[$0] : "" }
            noteClaudeWork(index, body)
            hibernationRecheck(id)
            return [:]
        case "process":
            if let pid = body["pid"] as? Int { noteAgentProcess(session, pid: pid) }
            return [:]
        case "queued":
            guard session.provider == .claude else { throw YmuxError.message("Pi uses native steering/follow-up delivery, not Claude background notifications") }
            guard string(body["threadId"]) == session.threadID else { return [:] }
            hibernationRecheck(id)
            // A task's end notification can stay queued without starting a turn
            // (a shell stopped in /tasks), so the task leaves the background
            // work now rather than at the next Stop (#253).
            if string(body["kind"]) == "task-notification", ["completed", "failed", "killed"].contains(string(body["taskStatus"])) {
                finishClaudeBackgroundTask(id, taskID: string(body["taskId"]))
            }
            if body["removed"] as? Bool == true {
                if body["pending"] as? Int == 0 { claudeQueued[id] = nil }
                return [:]
            }
            let reason = string(body["kind"]) == "task-notification"
                ? "A Claude Code background task finished; its notification arrives when this call returns"
                : "Claude Code queued a message for you; it arrives when this call returns"
            // A message queued between tool calls is still waiting when the
            // next wait starts, so that wait returns at once (#184). Plugins
            // without `pending` also report removals as new records.
            if inboxWaits[id] != nil { finishInboxWait(id, reason: reason) }
            else if body["pending"] != nil { claudeQueued[id] = reason }
            return [:]
        case "hook-skipped":
            // A skip notice can precede the completed event. It is diagnostic only.
            guard string(body["threadId"]) == session.threadID else { return [:] }
            let by = string(body["by"]), entry = string(body["event"]) + (by.isEmpty ? "" : " (\(by))")
            if !(claudeSkippedHooks[id] ?? []).contains(entry) { claudeSkippedHooks[id, default: []].append(entry) }
            return [:]
        case "attention":
            let key = "\(session.provider.rawValue):\(id):\(string(body["dialogId"]).isEmpty ? string(body["tool"]) : string(body["dialogId"]))"
            if !attention.contains(where: { $0.id == key }) {
                // Attention.title reads Question, Input needed (an MCP server's or Claude Code's own dialog) or Approval needed.
                let method = session.provider.rawValue + "/" + (["Question": "requestUserInput", "Input needed": "requestInput"][string(body["title"])] ?? "requestApproval")
                attention.append(Attention(id: key, wireID: key, method: method, params: ["tool": string(body["tool"])], sessionID: id, generation: 0))
                enqueueUpdate(from: id, kind: "Needs human input", detail: "Answer in the \(session.provider.title) terminal: " + string(body["tool"]))
                saveUI()
            }
            return [:]
        case "next-step-mail":
            if session.isGoalManager || session.isQuickChat || session.isSideChat { return offerClaudeInput(id, body) }
            guard string(body["threadId"]) == session.threadID, let text = claudeNextStepMail(session) else { return [:] }
            return ["text": text]
        case "denied-call", "denied-call-ran": return claudeDeniedCall(session, operation: operation, body: body)
        case "dialog": return try await claudeDialog(session, body: body)
        case "attention-resolved":
            if session.provider == .claude, !string(body["dialogId"]).isEmpty { closeClaudeDialog(id, dialogID: string(body["dialogId"])); return [:] }
            let key = "\(session.provider.rawValue):\(id):\(string(body["dialogId"]).isEmpty ? string(body["tool"]) : string(body["dialogId"]))"
            if attention.contains(where: { $0.id == key }) {
                attention.removeAll { $0.id == key }
                saveUI()
            }
            return [:]
        case "tool":
            let callID = string(body["id"])
            guard !callID.isEmpty else { throw YmuxError.message("Claude tool call has no identity") }
            let key = "\(session.provider.rawValue):\(session.threadID):\(callID)"
            if !claudeToolTasks.contains(key), state.toolResults[key] == nil {
                claudeToolTasks.insert(key)
                let params: Object = ["threadId": session.threadID, "callId": key, "tool": string(body["name"]), "arguments": Self.toolArguments(object(body["arguments"]))]
                Task {
                    // Reads can omit already delivered review comments even in a turn
                    // whose last model call compacted the conversation.
                    await self.refreshClaudeCompaction(session)
                    let result = await self.executeTool(id: key, params: params)
                    self.state.toolResults[key] = jsonText(result)
                    self.claudeToolTasks.remove(key)
                }
            }
            return [:]
        case "tool-abort":
            guard session.provider == .pi else { throw YmuxError.message("Unsupported operation") }
            finishInboxWait(id, reason: "\(session.provider.title) aborted this tool call")
            return [:]
        case "result":
            // Long poll: the plugin's hook budget excludes requests in flight (#125).
            let key = "\(session.provider.rawValue):\(session.threadID):\(string(body["id"]))"
            let deadline = Date().addingTimeInterval(claudeResultWait)
            func reply(_ value: Any) -> Object {
                // Human steering belongs to this delivery only, never to the cached
                // tool result. A subagent or an old plugin omits the turn ID.
                var response = offerClaudeInput(id, body)
                response["result"] = value
                return response
            }
            while true {
                if let result = state.toolResults[key], result != "pending", let data = result.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) { return reply(value) }
                // A call ymux is no longer running (for example, across a restart) never finishes.
                guard claudeToolTasks.contains(key) else { return reply(Self.toolFailure("ymux has no record of this tool call finishing, so its outcome is unknown. Inspect the affected sessions before retrying.")) }
                guard Date() < deadline else { return [:] }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        default: throw YmuxError.message("Unknown \(session.provider.title) operation")
        }
    }
    /// Its plugin connected: one that didn't in time and connects late has no problem any more (#405). The caller saves.
    func noteConnected(_ index: Int) {
        let s = state.sessions[index]
        if claudeNotConnected.remove(s.id) != nil, claudeStartProblems[s.id] == Self.notConnectedMessage(s) { claudeStartProblems[s.id] = nil }
        noteAwake(index)
    }
    /// Records a turn's end, as the plugin reported it. One that was recorded before, belongs
    /// to another conversation or isn't the running turn's changes nothing.
    @discardableResult func recordTerminalTurnEnd(_ index: Int, _ body: Object) -> Bool {
        let session = state.sessions[index], id = session.id, turn = string(body["turnId"])
        guard body["threadId"] == nil || string(body["threadId"]) == session.threadID else { return false }
        guard !turn.isEmpty, session.reportedTurnID != turn,
              session.activeTurn == nil || session.activeTurn == turn else { return false }
        confirmClaudeInput(index, body)
        state.sessions[index].claudeInputOffer = nil
        endClaudeTurnRequests(id)
        state.sessions[index].lastModelUsed = string(body["model"])
        let reason = string(body["reason"])
        let reachedOutputLimit = session.provider == .pi && reason == "length"
        let failed = reachedOutputLimit || ["error", "refusal"].contains(reason)
        let status = body["aborted"] as? Bool == true ? "interrupted" : failed ? "failed" : "completed"
        let answer = string(body["answer"])
        let limitMessage = "Pi stopped because the model reached its output token limit (maxTokens) before it finished."
        let output: String
        if status == "failed", reachedOutputLimit, answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            output = limitMessage + " Reply in this discussion to continue, or raise the model's maxTokens in pi."
        } else {
            output = failed && answer.isEmpty ? "\(session.provider.title) ended with \(reason); inspect its terminal before retrying." : answer
        }
        // Claude Code's turn event carries no error text: its history's last row has it (#503).
        let apiError = session.provider == .claude && status == "failed" && reason == "error" && answer.isEmpty
            ? Self.claudeTranscriptURL(threadID: session.threadID, workspace: session.workspace, projects: claudeProjectsDirectory).flatMap(ClaudeTurnHistory.lastAPIError) : nil
        var completed: Object = ["id": turn, "status": status, "items": [["type": "agentMessage", "text": apiError.map { "Claude Code ended with an API error: \($0)" } ?? output]]]
        if session.provider == .pi && status == "failed" {
            completed["error"] = ["message": reachedOutputLimit ? limitMessage : output]
        }
        if let apiError { completed["error"] = ["message": apiError] }
        observe("turn/completed", ["threadId": session.threadID, "turn": completed])
        // A message still queued starts the next turn.
        if body["starting"] as? Bool == true { noteClaudeTurnStarting(id) }
        if session.provider == .pi { setContext(index, tokens: body["tokens"] as? Int) } else { measureClaudeContext(id) }
        return true
    }
    /// The plugin said Claude Code is about to start a turn by itself, for a queued
    /// message or one it has just taken out of the queue (#378). Its heartbeat repeats
    /// this until the turn starts.
    func noteClaudeTurnStarting(_ id: String) {
        guard state.sessions.first(where: { $0.id == id })?.activeTurn == nil else { return }
        claudeTurnStartingAt[id] = Date()
        if !claudeStartingTurns.contains(id) { claudeStartingTurns.insert(id) }
    }
    func clearClaudeTurnStarting(_ id: String) {
        claudeTurnStartingAt[id] = nil
        if claudeStartingTurns.contains(id) { claudeStartingTurns.remove(id) }
    }
    /// Stops expecting a turn that the plugin no longer reports and that never started.
    func expireClaudeStartingTurns(now: Date) {
        for (id, reported) in claudeTurnStartingAt where now.timeIntervalSince(reported) > Self.claudeTurnStartingGrace { clearClaudeTurnStarting(id) }
    }
    static let claudeTurnStartingGrace: TimeInterval = 5
    /// Removes one ended task from a session's background work (#253). A task
    /// the list doesn't name by ID (an older plugin's report) waits for `Stop`.
    func finishClaudeBackgroundTask(_ id: String, taskID: String) {
        guard !taskID.isEmpty, var tasks = claudeBackgroundTasks[id], var ids = claudeBackgroundTaskIDs[id],
              ids.count == tasks.count, let index = ids.firstIndex(of: taskID) else { return }
        tasks.remove(at: index); ids.remove(at: index)
        claudeBackgroundTasks[id] = tasks.isEmpty ? nil : tasks
        claudeBackgroundTaskIDs[id] = tasks.isEmpty ? nil : ids
    }
    /// `exited` is set when the terminal's process ended by itself, with its
    /// status and last screen text; a terminal ymux closed passes nothing.
    public func claudeTerminalExited(_ id: String, exited: (status: UInt32?, output: String)? = nil) {
        let connected = claudeReady.contains(id)
        // A relaunched terminal must not receive commands the lost process may
        // already have applied. Waiters retain an unknown outcome, never replay.
        claudeCommands[id] = nil
        claudeReady.remove(id); claudeHeartbeats[id] = nil; claudePlugins[id] = nil; claudeCheckpoints[id] = nil; claudeBackgroundTasks[id] = nil; claudeBackgroundTaskIDs[id] = nil; claudeQueued[id] = nil; claudeSkippedHooks[id] = nil; claudeWorkReports[id] = nil; claudePluginFeatures[id] = nil; claudeAppliedSystemPromptDigests[id] = nil; claudeLaunchedSystemPrompt[id] = nil; clearClaudeTurnStarting(id); forgetClaudeDialogs(id)
        claudeAwaitingHeartbeat.remove(id)
        // A process that never connected is gone: what its problem said no longer holds (#405).
        if claudeNotConnected.remove(id) != nil {
            if let s = state.sessions.first(where: { $0.id == id }), claudeStartProblems[id] == Self.notConnectedMessage(s) { claudeStartProblems[id] = nil }
            hibernation.failures[id] = nil
        }
        if parkingTerminals.contains(id) { return }
        // A hibernated agent has no process to lose: one that ended was being started again (#390).
        if let s = state.sessions.first(where: { $0.id == id }), s.isHibernated {
            if let exited, !connected { claudeLaunchFailures[id] = Self.claudeLaunchFailure(status: exited.status, output: exited.output) }
            finishInboxWait(id, reason: "Claude terminal disconnected"); return
        }
        // ymux closed a settled finished-goal agent (for example at quit): nothing
        // was running, so it stays as it was instead of needing reconciliation (#210).
        if exited == nil, let s = state.sessions.first(where: { $0.id == id }), waitsForFinishedGoal(s) {
            finishInboxWait(id, reason: "Claude terminal disconnected"); return
        }
        let provider = state.sessions.first(where: { $0.id == id })?.provider ?? .claude
        var outcome = "\(provider == .claude ? "Claude" : provider.title) terminal disconnected; refresh to resume and reconcile before dispatch"
        if let exited, !connected {
            outcome = Self.claudeLaunchFailure(status: exited.status, output: exited.output)
            if provider != .claude { outcome = outcome.replacingOccurrences(of: "Claude Code", with: provider.title) }
            claudeLaunchFailures[id] = outcome
            if provider == .claude, Self.isClaudeConversationMissing(output: exited.output) {
                _ = noteClaudeConversationLost(id)
                finishInboxWait(id, reason: "Claude terminal disconnected")
                return
            }
        }
        if let i = state.sessions.firstIndex(where: { $0.id == id && $0.provider.terminalHosted }), !switchingModels.contains(id) {
            state.sessions[i].activity = "Unknown"
            state.sessions[i].lastOutcome = outcome
            saveUI()
        }
        finishInboxWait(id, reason: "Claude terminal disconnected")
    }
    func claudeCommand(_ id: String, operation: String, fields: Object = [:], timeout: TimeInterval = 60) async throws -> Object {
        // Once more if ymux stopped it just as it was found connected; nothing else waits in between.
        repeat { try await ensureTerminalCLI(id) } while !claudeReady.contains(id)
        let key = UUID().uuidString
        var command = fields; command["id"] = key; command["operation"] = operation
        if command["threadId"] == nil { command["threadId"] = state.sessions.first { $0.id == id }?.threadID ?? "" }
        claudeCommands[id, default: []].append(command)
        (terminals as? AgentRuns)?.headless[id]?.wake()
        let deadline = Date().addingTimeInterval(timeout)
        defer {
            claudeAcknowledgements[key] = nil
            claudeCommands[id]?.removeAll { string($0["id"]) == key }
        }
        while Date() < deadline {
            if let response = claudeAcknowledgements.removeValue(forKey: key) {
                if response["unknown"] as? Bool == true { throw YmuxError.message("The agent already claimed this command; its outcome is unknown. Inspect the conversation before retrying.") }
                if let error = response["error"] as? String { throw ClaudeRefused(message: error) }
                return object(response["result"])
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        claudeCommands[id]?.removeAll { string($0["id"]) == key }
        throw YmuxError.message("\(state.sessions.first { $0.id == id }?.provider.title ?? "Agent") did not acknowledge \(operation) in time; ymux takes it as not delivered.")
    }
    /// True when a connected Claude Code process was launched with an older system prompt
    /// than `terminalContext(session)` would produce now (#522).
    func claudeNeedsSystemPromptRefresh(_ session: Session) -> Bool {
        guard session.provider == .claude, !session.archived, !session.isHistoryOnly,
              claudeReady.contains(session.id),
              let applied = claudeAppliedSystemPromptDigests[session.id] else { return false }
        let context = terminalContext(session)
        let desired = context.text.isEmpty ? nil : Self.contextDigest(context.text)
        return applied != desired
    }

    /// Gracefully restarts an idle Claude Code process so `--resume` picks up an updated
    /// `--append-system-prompt(-file)` (#522). Respects `#390` single-process guarantees
    /// (SIGHUP + wait for exit before relaunch), preserves permission mode and `ownWork`,
    /// never interrupts active turns or running background tasks, and works even when
    /// `classic.Stop` is skipped by a managed plugin. If the session isn't safe to
    /// stop right now, defers cleanly to the next idle boundary.
    func refreshClaudeSystemPromptIfNeeded(_ id: String) async throws {
        guard let session = state.sessions.first(where: { $0.id == id }),
              claudeNeedsSystemPromptRefresh(session) else { return }
        guard session.activeTurn == nil, !claudeStartingTurns.contains(id),
              !switchingModels.contains(id), !restartingAgents.contains(id),
              !attention.contains(where: { $0.sessionID == id }),
              (executingTools[id] ?? 0) == 0,
              !claudeToolTasks.contains(where: { $0.hasPrefix("claude:\(session.threadID):") }),
              !externalTerminalIsOpen(id), session.terminalPID == nil,
              let terminals else { return }
        if let tasks = claudeBackgroundTasks[id], !tasks.isEmpty { return }
        if let work = claudeWorkReports[id], work.threadID == session.threadID, work.schedules.contains(where: \.isWakeup) { return }

        if claudePluginFeatures[id]?.contains("quiesce") == true {
            guard let report = try? await claudeQuiesce(id, milliseconds: hibernation.holdMilliseconds) else { return }
            let safe = report.idle && report.runningTools == 0 && !report.compacting
                && (report.queued ?? 0) == 0
                && report.draft == ""
                && report.tasks.isEmpty
                && !report.schedules.contains(where: \.isWakeup)
                && (report.surfaces == nil || report.surfaces == ["terminal"])
            guard safe,
                  let current = state.sessions.first(where: { $0.id == id }),
                  current.threadID == session.threadID,
                  current.activeTurn == nil, !claudeStartingTurns.contains(id) else {
                try? await releaseClaudeQuiesce(id)
                return
            }
            if let mode = report.permissionMode,
               let index = state.sessions.firstIndex(where: { $0.id == id }) {
                state.sessions[index].claudePermissionMode = ClaudePermissionMode(threadID: current.threadID, mode: mode)
            }
        }

        claudeGracefulRestarting.insert(id)
        defer { claudeGracefulRestarting.remove(id) }
        parkingTerminals.insert(id)
        terminals.hangUp(id)
        parkingTerminals.remove(id)
        do { try await waitForEarlierAgentProcesses(id) }
        catch { throw ClaudeNotConnected(message: error.localizedDescription) }
        try await ensureTerminalCLI(id)
    }

    func providerTurn(_ session: Session, text: String, human: Bool) async throws -> Object {
        if session.provider == .agy {
            return try await sendAgyTurn(session, text: text, human: human)
        }
        if session.provider.terminalHosted {
            if session.provider == .claude {
                try await refreshClaudeSystemPromptIfNeeded(session.id)
            }
            let current = state.sessions.first(where: { $0.id == session.id }) ?? session
            var fields = terminalContextFields(current)
            fields["text"] = text; fields["human"] = human
            // The plugin refuses it over text in the prompt box (#393): only the goal manager's mail asks.
            if emptyPromptBoxPrompts.contains(session.id) { fields["emptyPromptBox"] = true }
            return try await claudeCommand(session.id, operation: "prompt", fields: fields, timeout: terminalPromptAckTimeout)
        }
        var session = session
        if deferredThreads.contains(session.id) {
            // Launch didn't resume this finished goal's thread (#210).
            try await refresh(session.id)
            session = state.sessions.first(where: { $0.id == session.id }) ?? session
        }
        try await refreshCodexDeveloperInstructionsIfNeeded(session)
        session = state.sessions.first(where: { $0.id == session.id }) ?? session
        let params = turnParameters(["threadId": session.threadID, "input": [["type": "text", "text": text]]], session: session)
        return try await client.call("turn/start", params)
    }
    func interruptAndWait(_ id: String) async throws {
        if state.sessions.first(where: { $0.id == id })?.activeTurn == nil { return }
        do { try await interruptWork(id) }
        catch {
            guard state.sessions.first(where: { $0.id == id })?.provider == .codex,
                  error.localizedDescription.contains("no active turn") else { throw error }
            _ = try await refresh(id)
            if let settled = state.sessions.first(where: { $0.id == id }), settled.activeTurn == nil, settled.activity == "Idle" { return }
            try await Task.sleep(nanoseconds: 100_000_000)
            try await interruptWork(id)
        }
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let session = state.sessions.first(where: { $0.id == id }), session.activeTurn == nil, session.activity == "Idle" { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw YmuxError.message("Interruption is not confirmed. Reconcile this session before continuing.")
    }
}

extension Coordinator {
    func prepareClaude(_ session: Session) async throws { try await prepareTerminalCLI(session) }
    func ensureClaude(_ id: String, timeout: TimeInterval = 60) async throws { try await ensureTerminalCLI(id, timeout: timeout) }
    func refreshClaude(_ session: Session) async throws -> Object { try await refreshTerminalCLI(session) }
    func claudeRequest(_ id: String, operation: String, body: Object) async throws -> Object { try await terminalCLIRequest(id, operation: operation, body: body) }
    /// Claude Code's keys in a `tool.call` event beside the tool's own arguments. A plugin from
    /// before #395, still running in its process, sends the whole event as the arguments; no ymux
    /// tool takes an argument by these names.
    nonisolated static let toolCallEventKeys: Set<String> = ["tool", "tool_use_id", "agentId", "requestMeta"]
    nonisolated static func toolArguments(_ arguments: Object) -> Object { arguments.filter { !toolCallEventKeys.contains($0.key) } }
}
