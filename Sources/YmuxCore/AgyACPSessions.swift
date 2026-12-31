import Foundation
import YmuxProtocol
#if os(macOS)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Bounded in-memory FIFO store for full untruncated inline tool outputs (when ymux clips at
/// `agyToolOutputLimit` and no on-disk `outputFile` exists). Kept per ACP session so feed
/// snapshots stay small while the user can still open the full output on demand.
struct AgyBoundedToolOutputStore {
    struct Entry: Equatable, Sendable {
        let text: String
        let isComplete: Bool
    }

    static let maxItems = 30
    static let maxTotalBytes = 4 * 1024 * 1024

    private var order: [String] = []
    private var values: [String: Entry] = [:]
    private(set) var totalBytes = 0

    mutating func store(_ text: String, for itemID: String, older: Bool = false) {
        // Codex pages arrive newest first. An older output must not evict a newer one.
        if older, order.count >= Self.maxItems || (!order.isEmpty && totalBytes + text.utf8.count > Self.maxTotalBytes) { return }
        let stored: String
        let isComplete: Bool
        if text.utf8.count > Self.maxTotalBytes {
            stored = AgyToolOutputFiles.utf8SafePrefix(Array(text.utf8.prefix(Self.maxTotalBytes)), wasTruncated: true)
            isComplete = false
        } else {
            stored = text
            isComplete = true
        }
        let storedBytes = stored.utf8.count
        if let old = values.removeValue(forKey: itemID) {
            totalBytes -= old.text.utf8.count
            order.removeAll { $0 == itemID }
        }
        while !order.isEmpty && (order.count >= Self.maxItems || totalBytes + storedBytes > Self.maxTotalBytes) {
            let evicted = order.removeFirst()
            if let old = values.removeValue(forKey: evicted) {
                totalBytes -= old.text.utf8.count
            }
        }
        if older { order.insert(itemID, at: 0) } else { order.append(itemID) }
        values[itemID] = Entry(text: stored, isComplete: isComplete)
        totalBytes += storedBytes
    }

    func text(for itemID: String) -> String? { values[itemID]?.text }
    func entry(for itemID: String) -> Entry? { values[itemID] }

    mutating func clear() {
        order.removeAll()
        values.removeAll()
        totalBytes = 0
    }
}

/// Safe file helpers for Antigravity tool outputs (bounded preview reads on the owning host
/// and temporary `.txt` exports for opening clipped inline outputs in the user's editor).
public enum AgyToolOutputFiles {
    /// Writes `text` to a private temporary `.txt` file (`0700` folder, `0600` file, refusing
    /// symlinks) so the UI can open full tool outputs in the user's default editor.
    public static func writeTemporaryOutput(
        _ text: String,
        title: String?,
        itemID: String,
        in root: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        let dir = root.appendingPathComponent("ymux-tool-output", isDirectory: true)
        var dirInfo = stat()
        if lstat(dir.path, &dirInfo) == 0 {
            guard (dirInfo.st_mode & S_IFMT) == S_IFDIR else {
                throw YmuxError.message("Temporary output folder is not a regular directory.")
            }
        } else {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let rawSlug = (title ?? "tool-output").lowercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "-"
        }
        let collapsed = String(rawSlug).split(separator: "-").joined(separator: "-")
        let slug = String((collapsed.isEmpty ? "tool-output" : collapsed).prefix(40))
        let digest = PortableSHA256.hash(data: Data(itemID.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let file = dir.appendingPathComponent("\(slug)-\(digest).txt")

        var fileInfo = stat()
        if lstat(file.path, &fileInfo) == 0 {
            guard (fileInfo.st_mode & S_IFMT) == S_IFREG else {
                throw YmuxError.message("Refused to overwrite non-regular output file.")
            }
            try FileManager.default.removeItem(at: file)
        }
        try Data(text.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    /// True only for Antigravity's own `.system_generated/steps/...` or `.system_generated/tasks/...`
    /// output files, preventing prompt-injected `file://` paths from triggering host-side reads.
    static func isAgyGeneratedOutputPath(_ path: String) -> Bool {
        guard let normalized = LedgerMarkdown.normalizedFileLinkPath(path) else { return false }
        let lower = normalized.lowercased()
        guard lower.hasSuffix(".txt") || lower.hasSuffix(".log") else { return false }
        return normalized.contains("/.system_generated/steps/") || normalized.contains("/.system_generated/tasks/")
    }

    /// Safely reads a bounded UTF-8 preview of an Antigravity-generated regular output file
    /// using `O_NOFOLLOW | O_NONBLOCK` so symlinks, FIFOs, and huge files cannot block or bloat memory.
    static func readBoundedPreview(at path: String, maxChars: Int) -> (preview: String, totalBytes: Int, truncated: Bool)? {
        guard isAgyGeneratedOutputPath(path), maxChars > 0 else { return nil }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let totalBytes = max(0, Int(info.st_size))
        let maxBytes = min(totalBytes, maxChars * 4 + 4)
        var buffer = [UInt8]()
        buffer.reserveCapacity(maxBytes)
        var chunk = [UInt8](repeating: 0, count: min(max(maxBytes, 1), 16_384))
        while buffer.count < maxBytes {
            let want = min(chunk.count, maxBytes - buffer.count)
            let n = read(fd, &chunk, want)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        let readTruncated = buffer.count < totalBytes
        let decoded = utf8SafePrefix(buffer, wasTruncated: readTruncated).replacingOccurrences(of: "\r\n", with: "\n")
        let clipped: String
        let charTruncated: Bool
        if decoded.count > maxChars {
            clipped = String(decoded.prefix(maxChars))
            charTruncated = true
        } else {
            clipped = decoded
            charTruncated = false
        }
        return (clipped, totalBytes, readTruncated || charTruncated)
    }

    static func regularFileSize(at path: String) -> Int? {
        guard isAgyGeneratedOutputPath(path) else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return max(0, Int(info.st_size))
    }

    static func utf8SafePrefix(_ bytes: [UInt8], wasTruncated: Bool) -> String {
        guard wasTruncated, !bytes.isEmpty else {
            return String(decoding: bytes, as: UTF8.self)
        }
        var end = bytes.count
        var continuations = 0
        while end > 0 && continuations < 3 && (bytes[end - 1] & 0xC0) == 0x80 {
            end -= 1
            continuations += 1
        }
        if end > 0 {
            let lead = bytes[end - 1]
            let expected: Int
            if (lead & 0x80) == 0 { expected = 1 }
            else if (lead & 0xE0) == 0xC0 { expected = 2 }
            else if (lead & 0xF0) == 0xE0 { expected = 3 }
            else if (lead & 0xF8) == 0xF0 { expected = 4 }
            else { expected = 0 }
            let actual = bytes.count - (end - 1)
            if expected == 0 || actual < expected {
                return String(decoding: bytes[..<(end - 1)], as: UTF8.self)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Per-session live Antigravity ACP runtime managed directly by `Coordinator`.
/// Replaces the legacy 7-channel TUI + helper binary integration with direct stdio JSON-RPC
/// and a per-session Streamable HTTP MCP endpoint hosted on `TerminalCLITransport`.
@MainActor final class AgyACPSession {
    struct PendingPermission {
        let id: String
        let wireID: Any
        let toolCallID: String
        let toolName: String
        let args: Object
        let allowOptionID: String
        let denyOptionID: String
    }

    let sessionID: String
    let client: AgyACPClient
    let mcpServerName: String
    var acpSessionID: String = ""
    var connected = false
    var replay = AgyTranscriptTimes.Replay()
    var replayingHistory = false
    var suppressingReplayFeed = false
    var closing = false
    var failure: String?

    struct PendingCompaction {
        let itemID: String
        let previousTokens: Int
    }

    var activePromptIDs: Set<UUID> = []
    var currentTurnID: String?
    var interrupting = false
    var expectingCompaction = false
    var pendingCompaction: PendingCompaction?

    var appliedSystemPromptDigest: String?
    var reportedModel: ModelChoice?
    var peakContextTokens = 0
    var contextWindowSize = 0
    var usage = AgyUsageCounter()
    var latestUsage: Int?
    var sandboxRequests = Set<String>()
    var toolClocks: [String: Date] = [:]
    var approvalStarts: [String: Date] = [:]
    var decisions: [String: FeedDecision] = [:]

    func decided(_ call: String, _ value: FeedDecision) {
        if let waiting = approvalStarts.removeValue(forKey: call), let start = toolClocks[call] {
            toolClocks[call] = start.addingTimeInterval(Date().timeIntervalSince(max(waiting, start)))
        }
        decisions[call] = value
    }

    func finishTool(_ call: String, at now: Date = Date()) -> Int? {
        guard let start = toolClocks.removeValue(forKey: call), approvalStarts[call] == nil,
              start <= now else { return nil }
        return Int(now.timeIntervalSince(start) * 1000)
    }

    var pendingPermissions: [String: PendingPermission] = [:]
    var runningTools: [String: String] = [:]
    var backgroundTools: Set<String> = []

    var feedItems: [AgentFeedItem] = []

    /// agy may give a thought and its reply the same step ID. Keep their feed IDs
    /// distinct, and fall back to fresh IDs for missing or reused identifiers.
    func messageItemID(_ kind: AgentFeedItem.Kind, message: String) -> String {
        let id = kind.rawValue + ":" + message
        guard message.hasPrefix("step-"), !feedItems.contains(where: { $0.id == id }) else {
            return UUID().uuidString
        }
        return id
    }

    var fullToolOutputs = AgyBoundedToolOutputStore()
    var steps: [AgentFeedStep] = []
    var stepsUpdatedInCurrentTurn = false
    var activeStatus: String?
    var currentThoughtItemID: String?
    var currentAssistantItemID: String?
    var lastAssistantMessageID: String?
    var currentAssistantText = ""
    var lastNonEmptyAssistantText = ""
    var feedFlushTask: Task<Void, Never>?

    init(sessionID: String, client: AgyACPClient) {
        self.sessionID = sessionID
        self.client = client
        let short = sessionID.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        self.mcpServerName = "ymux_\(short)"
    }

    var isIdle: Bool {
        connected && !closing && failure == nil && activePromptIDs.isEmpty && pendingPermissions.isEmpty
    }
}

extension Coordinator {
    static let agyFeedItemLimit = 400
    static let agyToolOutputLimit = 12_000
    nonisolated static let agyToolArgumentsLimit = 6_000
    private static let agyReadOnlyAllowedTools: Set<String> = [
        "read_file", "search_web", "list_resources", "read_resource"
    ]

    static func agyStepsAreAllTerminal(_ steps: [AgentFeedStep]) -> Bool {
        !steps.isEmpty && steps.allSatisfy { $0.status == .done || $0.status == .skipped }
    }

    // MARK: - Folders & Work Summary

    /// Keep additional folders consistent across ACP `--add-dir` and `additionalDirectories`.
    static func agyAdditionalFolders(_ folders: [String], excluding workspace: String? = nil) -> [String] {
        var seen = Set<String>()
        if let workspace { seen.insert(FolderTrust.canonical(workspace)) }
        return folders.compactMap { folder in
            guard folder.hasPrefix("/"), !folder.contains("\0") else { return nil }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue else { return nil }
            let path = FolderTrust.canonical(folder)
            guard path != "/", seen.insert(path).inserted else { return nil }
            return path
        }
    }

    func agyFolders(for session: Session, environment: [String: String]? = nil) -> [String] {
        var folders = project(for: session).map { [$0.path] + $0.workspaces } ?? []
        if let kind = discussionKind(session.id), let folder = discussionAttachmentDirectory(kind) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            folders.append(folder.path)
        }
        folders += agyRepositoryCandidates(gitRoot: repositoryGitRoot(environment))
        return Self.agyAdditionalFolders(folders, excluding: session.workspace)
    }

    func agyWorkSummary(_ id: String) -> String {
        guard let acp = agyACPSessions[id], acp.connected, acp.failure == nil else { return "not connected" }
        var items: [String] = []
        if !acp.backgroundTools.isEmpty {
            let n = acp.backgroundTools.count
            items.append(n == 1 ? "1 background task" : "\(n) background tasks")
        }
        if !acp.pendingPermissions.isEmpty {
            items.append("approval needed")
        }
        if (executingTools[id] ?? 0) > 0 || !acp.runningTools.isEmpty {
            items.append("tool in progress")
        }
        return items.isEmpty ? "none reported" : items.joined(separator: ", ")
    }

    func agyFullToolOutput(sessionID: String, itemID: String) -> String? {
        agyACPSessions[sessionID]?.fullToolOutputs.text(for: itemID)
    }

    func agyFullToolOutputEntry(sessionID: String, itemID: String) -> (text: String, isComplete: Bool)? {
        agyACPSessions[sessionID]?.fullToolOutputs.entry(for: itemID).map { ($0.text, $0.isComplete) }
    }

    func clearAgyAttention(_ id: String) {
        guard attention.contains(where: { $0.sessionID == id && $0.method.hasPrefix("agy/") }) else { return }
        attention.removeAll { $0.sessionID == id && $0.method.hasPrefix("agy/") }
        if !attention.contains(where: { $0.sessionID == id }) {
            state.supervisorUpdates?.removeAll { $0.sourceID == id && $0.kind == "Needs human input" && $0.delivery == "pending" }
        }
    }

    // MARK: - Transport & Process Lifecycle

    func ensureTransportRunning() async throws -> TerminalCLITransport {
        if let existing = claudeTransport { return existing }
        let transport = try TerminalCLITransport()
        transport.onRequest = { [weak self] target, operation, body in
            guard let self else { throw YmuxError.message("ymux closed") }
            if target == "agy-mcp" {
                return try await self.agyMCPRequest(sessionID: operation, body: body)
            }
            return try await self.terminalCLIRequest(target, operation: operation, body: body)
        }
        try await transport.start()
        if let existing = claudeTransport {
            transport.stop()
            return existing
        }
        claudeTransport = transport
        return transport
    }

    private func runOneTimeAgyLegacyCleanup() {
        guard cleansLegacyAgyConfig, !agyLegacyCleaned else { return }
        agyLegacyCleaned = true
        let configDir = agyConfigDirectory
        Task.detached(priority: .utility) {
            _ = AgyLegacyConfigCleanup.removeLegacyEntries(in: configDir)
        }
    }

    /// Ensures a live `AgyACPSession` is running, initialized, and configured for `id`.
    /// Coalesces concurrent calls for the same session so only one `agy acp` process spawns.
    @discardableResult
    func ensureAgyACP(_ id: String) async throws -> AgyACPSession {
        if let existing = agyACPSessions[id], existing.connected, existing.failure == nil, existing.client.isRunning {
            if claudeStartProblems[id] != nil {
                claudeStartProblems[id] = nil
            }
            return existing
        }
        if let inFlightTask = agyConnecting[id] {
            return try await inFlightTask.value
        }
        let task = Task<AgyACPSession, Error> { @MainActor [weak self] in
            guard let self else { throw YmuxError.message("ymux closed") }
            return try await self.connectAgyACP(id)
        }
        agyConnecting[id] = task
        defer { agyConnecting[id] = nil }
        return try await task.value
    }

    private func connectAgyACP(_ id: String) async throws -> AgyACPSession {
        runOneTimeAgyLegacyCleanup()
        guard let session = state.sessions.first(where: { $0.id == id }),
              session.provider == .agy, !session.archived, !session.isHistoryOnly else {
            throw YmuxError.message("Choose an active Antigravity session.")
        }
        try validateAgySession(readOnly: session.readOnly)

        // Close any stale/dead instance for this session first.
        if let stale = agyACPSessions.removeValue(forKey: id) {
            stale.closing = true
            stale.feedFlushTask?.cancel()
            stale.client.stop()
        }

        let transport = try await ensureTransportRunning()
        let executable = agyExecutable
        let environment = await loadTerminalEnvironment()

        // Cached (5 min TTL) version & model catalog check.
        try await Task.detached {
            _ = try AgyCatalog.load(executable: executable, environment: environment)
        }.value

        guard let current = state.sessions.first(where: { $0.id == id }),
              current.provider == .agy, !current.archived, !current.isHistoryOnly else {
            throw ClaudeNotConnected(message: "This Antigravity session is no longer active.")
        }

        let addDirs = agyFolders(for: current, environment: environment)
        let client = try AgyACPClient(executable: executable, cwd: current.workspace, addDirs: addDirs, environment: environment)
        let acp = AgyACPSession(sessionID: id, client: client)

        client.onUpdate = { [weak self, weak acp] params in
            guard let self, let acp, self.agyACPSessions[id] === acp else { return }
            self.handleAgyUpdate(id, acp: acp, params: params)
        }
        client.onPermissionRequest = { [weak self, weak acp] wireID, params in
            guard let self, let acp, self.agyACPSessions[id] === acp else { return }
            self.handleAgyPermissionRequest(id, acp: acp, wireID: wireID, params: params)
        }
        client.onExit = { [weak self, weak acp] status, stderrText in
            guard let self, let acp, self.agyACPSessions[id] === acp else { return }
            self.handleAgyProcessExit(id, acp: acp, status: status, stderrText: stderrText)
        }

        agyACPSessions[id] = acp
        do {
            try client.start()

            // 1. ACP initialize handshake
            _ = try await client.call("initialize", params: [
                "protocolVersion": 1,
                "clientCapabilities": [
                    "fs": ["readTextFile": false, "writeTextFile": false],
                    "terminal": false
                ]
            ], timeout: 30)

            guard let latest = state.sessions.first(where: { $0.id == id }),
                  !latest.archived, agyACPSessions[id] === acp else {
                throw YmuxError.message("This Antigravity session was closed while connecting.")
            }

            // 2. Prepare per-session Streamable HTTP MCP server & system prompt append
            let mcpServers = agyMCPServers(for: latest, mcpServerName: acp.mcpServerName, transport: transport)
            let systemPrompt = agySystemPrompt(for: latest)
            let meta: Object = systemPrompt.text.isEmpty ? [:] : ["antigravity": ["systemPrompt": ["append": systemPrompt.text]]]

            // 3. Create or load ACP session
            let isPlaceholder = latest.threadID.isEmpty || latest.threadID == "agy-new-" + id || UUID(uuidString: latest.threadID) == nil
            var createdNew = false

            if isPlaceholder {
                var newParams: Object = ["cwd": latest.workspace, "mcpServers": mcpServers]
                if !addDirs.isEmpty { newParams["additionalDirectories"] = addDirs }
                if !meta.isEmpty { newParams["_meta"] = meta }
                let res = try await client.call("session/new", params: newParams, timeout: 45)
                let newID = string(res["sessionId"])
                guard !newID.isEmpty else { throw YmuxError.message("Antigravity ACP did not return a session ID.") }
                acp.acpSessionID = newID
                createdNew = true
            } else {
                var loadParams: Object = ["sessionId": latest.threadID, "cwd": latest.workspace, "mcpServers": mcpServers]
                if !addDirs.isEmpty { loadParams["additionalDirectories"] = addDirs }
                if !meta.isEmpty { loadParams["_meta"] = meta }
                let previous = acp.feedItems.isEmpty ? liveOutput.feed(for: id) : acp.feedItems
                let brain = agyMCPDirectory.deletingLastPathComponent().appendingPathComponent("brain")
                let transcript = Task.detached(priority: .utility) { [conversation = latest.threadID] in
                    AgyTranscriptTimes.read(brainDir: brain, conversationID: conversation)
                }
                defer { acp.replay = .init() }
                acp.replayingHistory = true
                acp.feedItems = []
                acp.fullToolOutputs.clear()
                acp.steps = []
                acp.stepsUpdatedInCurrentTurn = false
                do {
                    _ = try await client.call("session/load", params: loadParams, timeout: 60)
                    acp.acpSessionID = latest.threadID
                    acp.replayingHistory = false
                    if acp.feedItems.isEmpty {
                        acp.feedItems = previous
                    } else {
                        let times = await transcript.value
                        times.restore(&acp.feedItems, replay: acp.replay, previous: previous)
                    }
                    if !acp.steps.isEmpty, (!acp.stepsUpdatedInCurrentTurn || Self.agyStepsAreAllTerminal(acp.steps)) {
                        acp.steps = []
                    }
                } catch {
                    acp.replayingHistory = false
                    // If the session never had a turn, recover cleanly by creating a fresh conversation.
                    if latest.reportedTurnID == nil {
                        var newParams: Object = ["cwd": latest.workspace, "mcpServers": mcpServers]
                        if !addDirs.isEmpty { newParams["additionalDirectories"] = addDirs }
                        if !meta.isEmpty { newParams["_meta"] = meta }
                        let res = try await client.call("session/new", params: newParams, timeout: 45)
                        let newID = string(res["sessionId"])
                        guard !newID.isEmpty else { throw error }
                        acp.acpSessionID = newID
                        createdNew = true
                    } else {
                        throw error
                    }
                }
            }

            // 4. Configure model, thought level, and permission mode
            if let choice = latest.modelChoice, choice.provider == .agy, !choice.model.isEmpty {
                try await applyAgyConfig(acp, choice: choice, readOnly: latest.readOnly)
            } else {
                _ = try await client.call("session/set_config_option", params: [
                    "sessionId": acp.acpSessionID,
                    "configId": "mode",
                    "value": latest.readOnly ? "plan" : "auto"
                ], timeout: 20)
            }

            // 5. Commit connected state
            guard let index = state.sessions.firstIndex(where: { $0.id == id }),
                  agyACPSessions[id] === acp else {
                throw YmuxError.message("This Antigravity session was closed while connecting.")
            }
            if createdNew, state.sessions[index].threadID != acp.acpSessionID {
                state.sessions[index].threadID = acp.acpSessionID
            }
            acp.connected = true
            acp.appliedSystemPromptDigest = systemPrompt.digest
            if claudeStartProblems[id] != nil {
                claudeStartProblems[id] = nil
            }
            if claudeLaunchFailures[id] != nil {
                claudeLaunchFailures[id] = nil
            }

            if let interrupted = state.sessions[index].activeTurn {
                returnLostTurn(id, turnID: interrupted)
                observe("turn/completed", ["threadId": state.sessions[index].threadID, "turn": ["id": interrupted, "status": "interrupted", "items": []]])
            }
            state.sessions[index].activity = "Idle"
            state.sessions[index].activeTurn = nil
            state.sessions[index].reviewToolRevision = Self.reviewToolRevision
            if state.sessions[index].lastOutcome.hasSuffix(Self.disconnectedOutcomeSuffix) {
                state.sessions[index].lastOutcome = ""
            }
            terminalStartedAt[id] = Date()
            noteAwake(index)
            if let digest = systemPrompt.digest {
                let previous = state.sessions[index].claudeHeldContext
                let changed = previous?.threadID == state.sessions[index].threadID && previous?.digest != digest
                state.sessions[index].claudeHeldContext = HeldContext(threadID: state.sessions[index].threadID, digest: digest)
                noteApplicationContext(
                    index,
                    threadID: state.sessions[index].threadID,
                    sent: .init(digest: digest, parts: systemPrompt.parts, bytes: systemPrompt.text.utf8.count),
                    turnID: nil,
                    viaTurn: false,
                    didSend: createdNew || changed
                )
            }
            try persist("agy.connected")
            flushAgyFeed(id, acp: acp)
            return acp
        } catch {
            if agyACPSessions[id] === acp {
                agyACPSessions.removeValue(forKey: id)
            }
            if !acp.activePromptIDs.isEmpty { callLedgers[id]?.resetSegment() }
            acp.usage.invalidate()
            acp.closing = true
            acp.feedFlushTask?.cancel()
            client.stop()
            cleanupAgyMCPDir(serverName: acp.mcpServerName)
            if let current = state.sessions.first(where: { $0.id == id }), !current.archived, !current.isHistoryOnly {
                claudeStartProblems[id] = error.localizedDescription
            }
            if error is NothingDelivered { throw error }
            throw ClaudeNotConnected(message: error.localizedDescription)
        }
    }

    private func agyMCPServers(for session: Session, mcpServerName: String, transport: TerminalCLITransport) -> [Object] {
        let roleTools = Self.dynamicTools(for: session, localTasks: offersLocalTasks)
        guard !roleTools.isEmpty else { return [] }
        return [[
            "type": "http",
            "name": mcpServerName,
            "url": transport.agyMCPEndpoint(for: session.id),
            "headers": [["name": "Authorization", "value": "Bearer " + transport.token]]
        ]]
    }

    func agySystemPrompt(for session: Session) -> (text: String, digest: String?, parts: ApplicationContextParts?) {
        let context = terminalContext(session)
        var appendText = context.text
        if session.readOnly {
            let roNote = "READ-ONLY SESSION: Do not create, edit, or delete files, or run commands that modify state. Only read and inspect."
            appendText = appendText.isEmpty ? roNote : appendText + "\n\n" + roNote
        }
        return (appendText, appendText.isEmpty ? nil : Self.contextDigest(appendText), context.parts)
    }

    /// Refreshes Antigravity's `_meta.antigravity.systemPrompt.append` at an idle turn boundary
    /// via in-place `session/load` on the live ACP subprocess (falling back to a fresh ACP
    /// connection if in-place reload fails). Only advances `appliedSystemPromptDigest` after the
    /// refresh succeeds, and never interrupts an active turn or steer.
    @discardableResult
    private func refreshAgySystemPromptIfNeeded(_ id: String, acp: AgyACPSession) async throws -> AgyACPSession {
        guard acp.isIdle,
              let session = state.sessions.first(where: { $0.id == id && $0.provider == .agy && !$0.archived }) else {
            return acp
        }
        let prompt = agySystemPrompt(for: session)
        guard prompt.digest != acp.appliedSystemPromptDigest,
              !acp.acpSessionID.isEmpty,
              UUID(uuidString: acp.acpSessionID) != nil else {
            return acp
        }
        let transport = try await ensureTransportRunning()
        let environment = await loadTerminalEnvironment()
        let addDirs = agyFolders(for: session, environment: environment)
        let mcpServers = agyMCPServers(for: session, mcpServerName: acp.mcpServerName, transport: transport)
        var loadParams: Object = ["sessionId": acp.acpSessionID, "cwd": session.workspace, "mcpServers": mcpServers]
        if !addDirs.isEmpty { loadParams["additionalDirectories"] = addDirs }
        if !prompt.text.isEmpty {
            loadParams["_meta"] = ["antigravity": ["systemPrompt": ["append": prompt.text]]]
        }
        acp.replayingHistory = true
        acp.suppressingReplayFeed = true
        do {
            _ = try await acp.client.call("session/load", params: loadParams, timeout: 60)
            acp.replayingHistory = false
            acp.suppressingReplayFeed = false
            if let latest = state.sessions.first(where: { $0.id == id }) {
                if let choice = latest.modelChoice, choice.provider == .agy, !choice.model.isEmpty {
                    try await applyAgyConfig(acp, choice: choice, readOnly: latest.readOnly)
                } else {
                    _ = try await acp.client.call("session/set_config_option", params: [
                        "sessionId": acp.acpSessionID,
                        "configId": "mode",
                        "value": latest.readOnly ? "plan" : "auto"
                    ], timeout: 20)
                }
            }
            acp.appliedSystemPromptDigest = prompt.digest
            if let index = state.sessions.firstIndex(where: { $0.id == id }) {
                let threadID = state.sessions[index].threadID
                state.sessions[index].claudeHeldContext = prompt.digest.map { HeldContext(threadID: threadID, digest: $0) }
                if let digest = prompt.digest {
                    noteApplicationContext(
                        index,
                        threadID: threadID,
                        sent: .init(digest: digest, parts: prompt.parts, bytes: prompt.text.utf8.count),
                        turnID: nil,
                        viaTurn: false,
                        didSend: true
                    )
                }
            }
            return acp
        } catch {
            acp.replayingHistory = false
            acp.suppressingReplayFeed = false
            // Fall back to a fresh ACP subprocess + session/load if in-place reload fails.
            closeAgyACP(id, preserveFeed: true)
            return try await ensureAgyACP(id)
        }
    }

    private func applyAgyConfig(_ acp: AgyACPSession, choice: ModelChoice, readOnly: Bool) async throws {
        _ = try await acp.client.call("session/set_config_option", params: [
            "sessionId": acp.acpSessionID,
            "configId": "model",
            "value": choice.model
        ], timeout: 20)
        if !choice.effort.isEmpty {
            _ = try await acp.client.call("session/set_config_option", params: [
                "sessionId": acp.acpSessionID,
                "configId": "thought_level",
                "value": choice.effort
            ], timeout: 20)
        }
        _ = try await acp.client.call("session/set_config_option", params: [
            "sessionId": acp.acpSessionID,
            "configId": "mode",
            "value": readOnly ? "plan" : "auto"
        ], timeout: 20)
        acp.reportedModel = choice
    }

    func refreshAgyACP(_ session: Session) async throws -> Object {
        if session.isHibernated {
            return ["thread": ["id": session.threadID, "status": ["type": "idle"], "turns": [] as [Object]] as Object]
        }
        _ = try await ensureAgyACP(session.id)
        guard let current = state.sessions.first(where: { $0.id == session.id }) else { return [:] }
        var turns: [Object] = []
        if let turn = current.reportedTurnID, let status = current.reportedTurnStatus {
            turns.append(["id": turn, "status": status])
        }
        if let active = current.activeTurn {
            turns.append(["id": active, "status": "inProgress"])
        }
        return ["thread": ["id": current.threadID, "status": ["type": current.activeTurn == nil ? "idle" : "active"], "turns": turns]]
    }

    func closeAgyACP(_ id: String, preserveFeed: Bool = false) {
        guard let acp = agyACPSessions.removeValue(forKey: id) else {
            if !preserveFeed { liveOutput.clearFeed(for: id) }
            return
        }
        acp.closing = true
        acp.feedFlushTask?.cancel()
        acp.feedFlushTask = nil
        acp.fullToolOutputs.clear()
        acp.pendingPermissions.removeAll()
        clearAgyAttention(id)
        claudeBackgroundTasks[id] = nil
        if !preserveFeed {
            liveOutput.clearFeed(for: id)
        }
        let sid = acp.acpSessionID
        let client = acp.client
        let serverName = acp.mcpServerName
        let mcpRoot = agyMCPDirectory
        Task {
            if !sid.isEmpty, client.isRunning {
                _ = try? await client.call("session/close", params: ["sessionId": sid], timeout: 2)
            }
            client.stop()
            try? FileManager.default.removeItem(at: mcpRoot.appendingPathComponent(serverName))
        }
    }

    func stopAllAgyACPSessions() {
        for id in Array(agyACPSessions.keys) {
            closeAgyACP(id, preserveFeed: true)
        }
    }

    func cleanupAgyMCPDir(serverName: String) {
        let dir = agyMCPDirectory.appendingPathComponent(serverName)
        try? FileManager.default.removeItem(at: dir)
    }

    private func handleAgyProcessExit(_ id: String, acp: AgyACPSession, status: Int32, stderrText: String) {
        guard !acp.closing else { return }
        acp.usage.invalidate()
        callLedgers[id]?.resetSegment()
        acp.activeStatus = nil
        let message: String
        if status == 0 {
            message = "Antigravity process exited."
        } else {
            let tail = stderrText.isEmpty ? "" : ": " + String(stderrText.suffix(300))
            message = "Antigravity process exited (status \(status))\(tail)"
            appendAgyFeedItem(acp, AgentFeedItem(kind: .status, text: message, title: "Disconnected", timestampKnown: true))
        }
        flushAgyFeed(id, acp: acp)
        agyACPSessions.removeValue(forKey: id)
        acp.pendingPermissions.removeAll()
        clearAgyAttention(id)
        claudeBackgroundTasks[id] = nil
        cleanupAgyMCPDir(serverName: acp.mcpServerName)

        acp.failure = message
        if let i = state.sessions.firstIndex(where: { $0.id == id && $0.provider == .agy }), !switchingModels.contains(id) {
            let hadTurn = state.sessions[i].activeTurn != nil
            if let turn = state.sessions[i].activeTurn {
                returnLostTurn(id, turnID: turn)
                observe("turn/completed", ["threadId": state.sessions[i].threadID, "turn": ["id": turn, "status": "interrupted", "items": [["type": "agentMessage", "text": message]]]])
            }
            if !state.sessions[i].isHibernated, (acp.connected || hadTurn) {
                state.sessions[i].activity = "Unknown"
                state.sessions[i].lastOutcome = message
            }
            saveUI()
        }
        finishInboxWait(id, reason: "Antigravity process exited")
    }

    // MARK: - Streamable HTTP MCP Endpoint (`POST /agy-mcp/<sessionID>`)

    /// Handles MCP JSON-RPC requests from `agy acp`'s per-session HTTP MCP client.
    /// Returns `nil` for JSON-RPC notifications (HTTP `202 Accepted`).
    func agyMCPRequest(sessionID id: String, body: Object) async throws -> Object? {
        guard let session = state.sessions.first(where: { $0.id == id && !$0.archived && ($0.provider == .agy || $0.headless == true) }) else {
            throw YmuxError.message("This MCP session is no longer active.")
        }
        // JSON-RPC notifications carry no `id` and expect HTTP 202 Accepted with empty body.
        guard let reqID = body["id"], !(reqID is NSNull) else {
            return nil
        }
        let method = string(body["method"])
        let params = object(body["params"])

        switch method {
        case "initialize":
            let proto = string(params["protocolVersion"])
            return [
                "jsonrpc": "2.0",
                "id": reqID,
                "result": [
                    "protocolVersion": proto.isEmpty ? "2025-11-25" : proto,
                    "capabilities": ["tools": ["listChanged": true]],
                    "serverInfo": ["name": "ymux", "version": "1.0.0"]
                ]
            ]

        case "ping":
            return ["jsonrpc": "2.0", "id": reqID, "result": Object()]

        case "tools/list":
            let defs = Self.dynamicTools(for: session, localTasks: offersLocalTasks)
            let mcpTools: [Object] = defs.map { tool in
                var entry: Object = [
                    "name": string(tool["name"]),
                    "description": string(tool["description"]),
                    "inputSchema": tool["inputSchema"] ?? ["type": "object", "properties": Object()]
                ]
                if let annotations = tool["annotations"] { entry["annotations"] = annotations }
                // Claude Code otherwise looks tools up only when it searches for them.
                if session.provider == .claude { entry["_meta"] = ["anthropic/alwaysLoad": true] }
                return entry
            }
            return ["jsonrpc": "2.0", "id": reqID, "result": ["tools": mcpTools]]

        case "tools/call":
            let toolName = string(params["name"])
            let allowed = Self.dynamicTools(for: session, localTasks: offersLocalTasks)
            guard allowed.contains(where: { string($0["name"]) == toolName }) else {
                return [
                    "jsonrpc": "2.0",
                    "id": reqID,
                    "result": [
                        "content": [["type": "text", "text": "Tool '\(toolName)' is not available to this session."]],
                        "isError": true
                    ]
                ]
            }
            let callID = "\(session.provider.rawValue):\(session.threadID):\(UUID().uuidString)"
            let toolParams: Object = [
                "threadId": session.threadID,
                "callId": callID,
                "tool": toolName,
                "arguments": Self.toolArguments(object(params["arguments"]))
            ]
            let result = await executeTool(id: callID, params: toolParams)
            let success = result["success"] as? Bool ?? false
            let items = result["contentItems"] as? [Object] ?? []
            let text = items.compactMap { $0["text"] as? String }.joined(separator: "\n")
            return [
                "jsonrpc": "2.0",
                "id": reqID,
                "result": [
                    "content": [["type": "text", "text": text.isEmpty ? (success ? "OK" : "Tool call failed.") : text]],
                    "isError": !success
                ]
            ]

        default:
            return [
                "jsonrpc": "2.0",
                "id": reqID,
                "error": ["code": -32601, "message": "Method not found: \(method)"]
            ]
        }
    }

    // MARK: - Turns, Steer, Verbatim Prompt, Cancel & Model Switch

    private func buildAgyTurnText(_ session: Session, text: String, human: Bool, verbatim: Bool) -> String {
        if verbatim { return text }
        var body = (human ? "The user submitted through ymux:\n" : "") + text
        let perPrompt = [managerInboxPrompt(session), otherManagerContext(session)].compactMap { $0 }
        if !perPrompt.isEmpty {
            body += "\n\n<ymux-application-context>\n" + perPrompt.joined(separator: "\n\n") + "\n</ymux-application-context>"
        }
        return body
    }

    func sendAgyTurn(_ session: Session, text: String, human: Bool) async throws -> Object {
        let connected = try await ensureAgyACP(session.id)
        let acp = try await refreshAgySystemPromptIfNeeded(session.id, acp: connected)
        guard let current = state.sessions.first(where: { $0.id == session.id }), !current.archived else {
            throw YmuxError.message("Unknown session")
        }
        let turnID = UUID().uuidString
        let payloadText = buildAgyTurnText(current, text: text, human: human, verbatim: false)
        startAgyPromptTask(id: session.id, acp: acp, threadID: current.threadID, turnID: turnID, visibleText: text, wireText: payloadText, isSteer: false)
        return ["turn": ["id": turnID]]
    }

    @discardableResult
    func steerAgyTurn(_ id: String, text: String, human: Bool) async throws -> String? {
        guard let i = state.sessions.firstIndex(where: { $0.id == id && $0.provider == .agy && !$0.archived }) else {
            throw YmuxError.message("Choose an active Antigravity session.")
        }
        guard !switchingModels.contains(id), !inFlight.contains(id) else {
            throw YmuxError.message("Wait for the pending action before steering.")
        }
        guard let acp = agyACPSessions[id], acp.connected, let turnID = state.sessions[i].activeTurn else {
            throw ClaudeRefused(message: "Antigravity's turn ended before delivery. Send a new message.")
        }
        inFlight.insert(id); defer { inFlight.remove(id) }
        let before = state.sessions[i]
        let receipt = ActionReceipt(sessionID: id, operation: "turn/steer", detail: String(text.prefix(500)))
        state.receipts.append(receipt)
        state.sessions[i].intent = text
        state.sessions[i].revision += 1
        do { try persist("agy.steer_requested") }
        catch {
            state.receipts.removeAll { $0.id == receipt.id }
            state.sessions[i] = before
            throw error
        }
        let payloadText = buildAgyTurnText(state.sessions[i], text: text, human: human, verbatim: false)
        startAgyPromptTask(id: id, acp: acp, threadID: state.sessions[i].threadID, turnID: turnID, visibleText: text, wireText: payloadText, isSteer: true)
        setReceipt(receipt.id, "Accepted")
        finishInboxWait(id, reason: "New input received")
        try persist("agy.steer_accepted")
        return turnID
    }

    func promptAgySession(_ id: String, text: String, steers: Bool) async throws -> HostAPI.SessionPromptOutcome {
        let connected = try await ensureAgyACP(id)
        guard let session = state.sessions.first(where: { $0.id == id }), !session.archived else {
            throw YmuxError.message("Unknown session")
        }
        if let activeTurn = session.activeTurn {
            guard steers else { throw SessionTurnRunning() }
            startAgyPromptTask(id: id, acp: connected, threadID: session.threadID, turnID: activeTurn, visibleText: text, wireText: text, isSteer: true)
            return .steered
        }
        let acp = try await refreshAgySystemPromptIfNeeded(id, acp: connected)
        let current = state.sessions.first(where: { $0.id == id }) ?? session
        let turnID = UUID().uuidString
        startAgyPromptTask(id: id, acp: acp, threadID: current.threadID, turnID: turnID, visibleText: text, wireText: text, isSteer: false)
        return .started
    }

    private func startAgyPromptTask(id: String, acp: AgyACPSession, threadID: String, turnID: String, visibleText: String, wireText: String, isSteer: Bool) {
        let promptID = UUID()
        acp.latestUsage = nil
        acp.usage.begin(overlapping: !acp.activePromptIDs.isEmpty || isSteer)
        let log = ledger(id)
        if isSteer { log.resetSegment() } else { log.begin(turnID) }
        log.injection(wireText)
        acp.activePromptIDs.insert(promptID)
        if !isSteer {
            acp.currentTurnID = turnID
            acp.interrupting = false
            acp.currentAssistantText = ""
            acp.lastNonEmptyAssistantText = ""
            acp.currentAssistantItemID = nil
            acp.currentThoughtItemID = nil
            acp.lastAssistantMessageID = nil
            acp.stepsUpdatedInCurrentTurn = false
            if Self.agyStepsAreAllTerminal(acp.steps) {
                acp.steps = []
            }
            acp.activeStatus = "Thinking…"
        } else if Self.agyStepsAreAllTerminal(acp.steps) {
            acp.steps = []
            acp.stepsUpdatedInCurrentTurn = false
        }
        if visibleText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("/compact") {
            acp.expectingCompaction = true
        }
        appendAgyFeedItem(acp, AgentFeedItem(kind: .user, text: wireText, timestampKnown: true))
        flushAgyFeed(id, acp: acp)

        if !isSteer {
            observe("turn/started", ["threadId": threadID, "turn": ["id": turnID, "selfStarted": false] as Object])
        }

        let sid = acp.acpSessionID
        acp.client.startCall("session/prompt", params: [
            "sessionId": sid,
            "prompt": [["type": "text", "text": wireText]]
        ], timeout: nil) { [weak self, weak acp] result in
            MainActor.assumeIsolated {
                guard let self, let acp else { return }
                var stopReason = "end_turn"
                var errorMessage: String?
                switch result {
                case .success(let boxed):
                    stopReason = string(boxed.value["stopReason"])
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }

                acp.activePromptIDs.remove(promptID)
                // Concurrent steer resolves the earlier prompt immediately while the newer prompt
                // continues running. Only settle the turn once all active prompts finish.
                guard acp.activePromptIDs.isEmpty else { return }
                guard self.agyACPSessions[id] === acp else { return }

                if case .success(let response) = result,
                   var call = acp.usage.take(object(response.value["usage"]), turn: turnID, size: acp.contextWindowSize) {
                    call.stop = stopReason
                    self.recordCall(call, for: id, used: acp.latestUsage ?? call.prompt + call.output, acp: acp)
                }
                let finalTurnID = acp.currentTurnID ?? turnID
                acp.currentTurnID = nil
                let wasInterrupted = acp.interrupting || stopReason == "cancelled"
                acp.interrupting = false

                let wasExpectingCompact = acp.expectingCompaction
                acp.expectingCompaction = false
                if wasExpectingCompact, errorMessage == nil, !wasInterrupted {
                    self.noteAgyCompaction(id, acp: acp, previousTokens: acp.peakContextTokens, newTokens: nil)
                }

                acp.runningTools.removeAll()
                acp.backgroundTools.removeAll()
                acp.activeStatus = nil
                self.claudeBackgroundTasks[id] = nil
                self.rejectAllPendingAgyPermissions(id, acp: acp)
                let status: String
                if wasInterrupted {
                    status = "interrupted"
                } else if errorMessage != nil {
                    status = "failed"
                } else {
                    status = "completed"
                }

                if status == "completed", !acp.steps.isEmpty, !acp.stepsUpdatedInCurrentTurn {
                    acp.steps = []
                }

                let replyText = !acp.currentAssistantText.isEmpty
                    ? acp.currentAssistantText
                    : (!acp.lastNonEmptyAssistantText.isEmpty ? acp.lastNonEmptyAssistantText : (errorMessage ?? ""))

                if let errorMessage, !wasInterrupted {
                    self.appendAgyFeedItem(acp, AgentFeedItem(kind: .status, text: errorMessage, title: "Error", timestampKnown: true))
                }
                if acp.usage.valid, errorMessage == nil, let receipt = self.ledger(id).finish() {
                    self.appendAgyFeedItem(acp, receipt)
                } else if !acp.usage.valid || errorMessage != nil { self.ledger(id).breakContinuity() }
                acp.usage.invalidate()
                acp.toolClocks.removeAll()
                acp.approvalStarts.removeAll()
                acp.decisions.removeAll()
                acp.sandboxRequests.removeAll()
                self.flushAgyFeed(id, acp: acp)

                if let index = self.state.sessions.firstIndex(where: { $0.id == id }) {
                    self.state.sessions[index].lastModelUsed = acp.reportedModel?.model ?? self.state.sessions[index].modelChoice?.model ?? ""
                }
                var completedTurn: Object = [
                    "id": finalTurnID,
                    "status": status,
                    "items": [["type": "agentMessage", "text": replyText]]
                ]
                if let errorMessage, status == "failed" {
                    completedTurn["error"] = ["message": errorMessage]
                }
                let currentThread = self.state.sessions.first(where: { $0.id == id })?.threadID ?? threadID
                self.observe("turn/completed", ["threadId": currentThread, "turn": completedTurn])
                self.hibernationRecheck(id)
            }
        }
    }

    func interruptAgyTurn(_ id: String) async throws {
        guard let acp = agyACPSessions[id], acp.connected else {
            throw YmuxError.message("Antigravity is not connected.")
        }
        acp.interrupting = true
        rejectAllPendingAgyPermissions(id, acp: acp)
        try acp.client.notify("session/cancel", params: ["sessionId": acp.acpSessionID])
    }

    func switchAgyModel(_ id: String, to choice: ModelChoice) async throws {
        guard let acp = agyACPSessions[id], acp.connected, acp.client.isRunning else { return }
        let readOnly = state.sessions.first(where: { $0.id == id })?.readOnly ?? false
        try await applyAgyConfig(acp, choice: choice, readOnly: readOnly)
    }

    // MARK: - Escape Hatch: Open in Native Antigravity TUI

    /// Gracefully closes the ACP connection when idle and opens the conversation in the
    /// native `agy` TUI (for `/diff`, `/permissions`, `/usage`, `/logout`, etc.).
    public func openAgyInNativeTUI(_ id: String) async throws {
        guard let session = state.sessions.first(where: { $0.id == id }),
              session.provider == .agy, !session.archived, !session.isHistoryOnly else {
            throw YmuxError.message("Choose an active Antigravity session.")
        }
        guard session.activeTurn == nil, !inFlight.contains(id), !attention.contains(where: { $0.sessionID == id }) else {
            throw YmuxError.message("Wait for the current turn and any pending approvals to finish before opening Antigravity TUI.")
        }
        try validateAgySession(readOnly: session.readOnly)
        closeAgyACP(id, preserveFeed: true)
        let environment = await loadTerminalEnvironment()
        let folders = agyFolders(for: session, environment: environment)
        var args = [agyExecutable, "--no-server"]
        if UUID(uuidString: session.threadID) != nil {
            args += ["--conversation", session.threadID]
        }
        for folder in folders { args += ["--add-dir", folder] }
        if let choice = session.modelChoice, !choice.model.isEmpty {
            args += ["--model", choice.model + (choice.effort.isEmpty ? "" : "-" + choice.effort)]
        }
        let unsetLine = "unset " + Self.inheritedSessionVariables.joined(separator: " ")
        let cmdLine = args.map(CodexHost.quote).joined(separator: " ")
        let script = """
        #!/bin/zsh
        cd \(CodexHost.quote(session.workspace))
        \(unsetLine)
        exec \(cmdLine)
        """
        let path = directory.appendingPathComponent("agy-tui-\(session.id).command")
        try script.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        guard openLauncher?(path) == true else {
            throw YmuxError.message("macOS could not open the Antigravity terminal launcher.")
        }
    }

    // MARK: - ACP Stream Updates (`session/update`)

    private func handleAgyUpdate(_ id: String, acp: AgyACPSession, params: Object) {
        if acp.suppressingReplayFeed { return }
        let update = object(params["update"])
        let kind = string(update["sessionUpdate"])

        switch kind {
        case "user_message_chunk":
            let rawText = string(object(update["content"])["text"])
            guard !rawText.isEmpty else { return }
            let text = rawText
            if acp.replayingHistory { ledger(id).injection(rawText) }
            else { callLedgers[id]?.interrupt() }
            if var last = acp.feedItems.last, last.kind == .user {
                last.text += text
                acp.feedItems[acp.feedItems.count - 1] = last
            } else {
                if acp.replayingHistory {
                    acp.stepsUpdatedInCurrentTurn = false
                    if Self.agyStepsAreAllTerminal(acp.steps) {
                        acp.steps = []
                    }
                }
                let stamp = Self.resolveAgyUpdateTimestamp(update, replayingHistory: acp.replayingHistory)
                appendAgyFeedItem(acp, AgentFeedItem(kind: .user, text: text, timestamp: stamp.date, timestampKnown: stamp.known))
            }
            if acp.replayingHistory, let item = acp.feedItems.last { acp.replay.user(item.id, text: text) }
            scheduleAgyFeedFlush(id, acp: acp)

        case "agent_thought_chunk":
            let text = string(object(update["content"])["text"])
            guard !text.isEmpty else { return }
            let msgID = string(update["messageId"])
            if let thoughtID = acp.currentThoughtItemID,
               !acp.replayingHistory || msgID.isEmpty || acp.replay.messages[thoughtID] == msgID,
               let idx = acp.feedItems.lastIndex(where: { $0.id == thoughtID }),
               idx == acp.feedItems.count - 1 {
                acp.feedItems[idx].text += text
            } else {
                let stamp = Self.resolveAgyUpdateTimestamp(update, replayingHistory: acp.replayingHistory)
                let item = AgentFeedItem(id: acp.messageItemID(.thought, message: msgID), kind: .thought,
                                         text: text, title: "Thinking", timestamp: stamp.date, timestampKnown: stamp.known)
                acp.currentThoughtItemID = item.id
                if acp.replayingHistory { acp.replay.messages[item.id] = msgID }
                appendAgyFeedItem(acp, item)
            }
            if !acp.replayingHistory {
                acp.activeStatus = "Thinking…"
            }
            scheduleAgyFeedFlush(id, acp: acp)

        case "agent_message_chunk":
            let text = string(object(update["content"])["text"])
            guard !text.isEmpty else { return }
            let msgID = string(update["messageId"])
            acp.currentThoughtItemID = nil
            let sameBlock = acp.currentAssistantItemID != nil
                && acp.feedItems.last?.id == acp.currentAssistantItemID
                && (msgID.isEmpty || msgID == acp.lastAssistantMessageID)

            if sameBlock, let idx = acp.feedItems.indices.last {
                acp.feedItems[idx].text += text
            } else {
                let stamp = Self.resolveAgyUpdateTimestamp(update, replayingHistory: acp.replayingHistory)
                let item = AgentFeedItem(id: acp.messageItemID(.assistant, message: msgID), kind: .assistant,
                                         text: text, timestamp: stamp.date, timestampKnown: stamp.known)
                acp.currentAssistantItemID = item.id
                if acp.replayingHistory { acp.replay.messages[item.id] = msgID }
                acp.lastAssistantMessageID = msgID.isEmpty ? nil : msgID
                if !acp.replayingHistory {
                    acp.currentAssistantText = ""
                }
                appendAgyFeedItem(acp, item)
            }

            if !acp.replayingHistory {
                acp.currentAssistantText += text
                if !acp.currentAssistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    acp.lastNonEmptyAssistantText = acp.currentAssistantText
                }
                acp.activeStatus = "Responding…"
                if let index = state.sessions.firstIndex(where: { $0.id == id }) {
                    streamOutput(index, acp.currentAssistantText)
                }
            }
            scheduleAgyFeedFlush(id, acp: acp)

        case "tool_call", "tool_call_update":
            handleAgyToolUpdate(id, acp: acp, update: update)

        case "plan":
            let entries = update["entries"] as? [Object] ?? []
            let parsed = entries.enumerated().compactMap { idx, entry -> AgentFeedStep? in
                let title = string(entry["content"]).isEmpty ? string(entry["title"]) : string(entry["content"])
                guard !title.isEmpty else { return nil }
                return AgentFeedStep(id: "plan-\(idx)", title: title, status: Self.parseStepStatus(string(entry["status"])))
            }
            if !parsed.isEmpty {
                acp.steps = parsed
                acp.stepsUpdatedInCurrentTurn = true
                scheduleAgyFeedFlush(id, acp: acp)
            }

        case "usage_update":
            if let size = update["size"] as? Int, size > 0 { acp.contextWindowSize = size }
            if let used = update["used"] as? Int, used >= 0 {
                acp.latestUsage = used
                defer {
                    let log = ledger(id)
                    let usage = object(object(object(update["_meta"])["antigravity"])["turnUsage"])
                    if !acp.replayingHistory, let turn = acp.currentTurnID,
                       let sample = acp.usage.take(usage, turn: turn, size: acp.contextWindowSize) {
                        recordCall(sample, for: id, used: used, acp: acp)
                    } else {
                        log.meter.used = used
                        if acp.contextWindowSize > 0 { log.meter.ceiling = acp.contextWindowSize }
                        log.channel.update(log.meter)
                    }
                }
                if let index = state.sessions.firstIndex(where: { $0.id == id }) {
                    setContext(index, tokens: used)
                }
                guard !acp.replayingHistory else {
                    acp.peakContextTokens = max(acp.peakContextTokens, used)
                    return
                }
                if used > 0, let pending = acp.pendingCompaction {
                    acp.pendingCompaction = nil
                    acp.peakContextTokens = used
                    if pending.previousTokens > 0, used < pending.previousTokens,
                       let idx = acp.feedItems.lastIndex(where: { $0.id == pending.itemID }) {
                        acp.feedItems[idx].subtitle = Self.formatCompactionSubtitle(
                            previousTokens: pending.previousTokens,
                            newTokens: used
                        )
                        flushAgyFeed(id, acp: acp)
                    }
                    return
                }
                let autoDrop = acp.peakContextTokens >= 20_000 && used > 0
                    && Double(used) < Double(acp.peakContextTokens) * 0.55
                let manualDrop = acp.expectingCompaction && acp.peakContextTokens > 0 && used > 0
                    && Double(used) < Double(acp.peakContextTokens) * 0.85
                if autoDrop || manualDrop {
                    let prev = acp.peakContextTokens
                    acp.peakContextTokens = used
                    noteAgyCompaction(id, acp: acp, previousTokens: prev, newTokens: used)
                    acp.expectingCompaction = false
                } else {
                    acp.peakContextTokens = max(acp.peakContextTokens, used)
                }
            }

        case "config_option_update":
            let options = update["configOptions"] as? [Object] ?? []
            var modelID: String?
            var thoughtLevel: String?
            for opt in options {
                let cid = string(opt["id"])
                let cur = string(opt["currentValue"])
                if cid == "model", !cur.isEmpty { modelID = cur }
                else if cid == "thought_level", !cur.isEmpty { thoughtLevel = cur }
            }
            if let modelID, let choice = AgyCatalog.choice(modelID, effort: thoughtLevel) {
                acp.reportedModel = choice
            }

        default:
            break
        }
    }

    private func handleAgyToolUpdate(_ id: String, acp: AgyACPSession, update: Object) {
        let name = string(update["name"])
        let args = object(update["args"]).isEmpty ? object(update["rawInput"]) : object(update["args"])

        // Capture `update_steps` into the pinned live step checklist without cluttering the feed.
        if name == "update_steps" {
            if let rawSteps = args["steps"] as? [Object] {
                let parsed = rawSteps.enumerated().compactMap { idx, row -> AgentFeedStep? in
                    let title = string(row["title"])
                    guard !title.isEmpty else { return nil }
                    return AgentFeedStep(id: "step-\(idx)", title: title, status: Self.parseStepStatus(string(row["status"])))
                }
                if !parsed.isEmpty {
                    acp.steps = parsed
                    acp.stepsUpdatedInCurrentTurn = true
                    scheduleAgyFeedFlush(id, acp: acp)
                }
            }
            return
        }

        let callID = string(update["toolCallId"])
        let itemID = "tool:" + (callID.isEmpty ? UUID().uuidString : callID)
        let status = Self.parseToolStatus(string(update["status"]))
        let toolKind = string(update["kind"])
        let isBackground = name == "invoke_subagent" || name == "schedule"

        let rawTitle = string(update["title"])
        let (title, subtitle) = Self.formatToolPresentation(name: name, args: args, fallbackTitle: rawTitle)
        let extracted = Self.extractToolContent(update)
        let stamp = Self.resolveAgyUpdateTimestamp(update, replayingHistory: acp.replayingHistory)

        if let fullOutput = extracted.fullOutput {
            acp.fullToolOutputs.store(fullOutput, for: itemID)
        }

        acp.currentThoughtItemID = nil
        acp.currentAssistantItemID = nil

        if let existingIdx = acp.feedItems.lastIndex(where: { $0.id == itemID }) {
            var item = acp.feedItems[existingIdx]
            let effectiveName = !name.isEmpty ? name : item.text
            let hasDiff = (extracted.diffNew ?? item.diffNew) != nil
            if item.text.isEmpty, !name.isEmpty { item.text = name }
            if (!name.isEmpty || !rawTitle.isEmpty), !title.isEmpty { item.title = title }
            if !subtitle.isEmpty { item.subtitle = subtitle }
            if !toolKind.isEmpty { item.toolKind = toolKind }
            item.toolStatus = status
            if let diffPath = extracted.diffPath { item.diffPath = diffPath }
            if let diffOld = extracted.diffOld { item.diffOld = diffOld }
            if let diffNew = extracted.diffNew { item.diffNew = diffNew }
            if let textOutput = extracted.output, !textOutput.isEmpty { item.output = textOutput }
            if let outputFile = extracted.outputFile { item.outputFile = outputFile }
            if let outputTruncated = extracted.outputTruncated { item.outputTruncated = outputTruncated }
            if let outputTotalChars = extracted.outputTotalChars { item.outputTotalChars = outputTotalChars }
            if let outputFileBytes = extracted.outputFileBytes { item.outputFileBytes = outputFileBytes }
            if !args.isEmpty, let formattedArgs = Self.formatToolArguments(args, toolName: effectiveName, hasDiff: hasDiff) {
                item.arguments = formattedArgs
            }
            if !item.hasKnownTimestamp, let parsed = Self.parseAgyUpdateTimestamp(update) {
                item.timestamp = parsed
                item.timestampKnown = true
            }
            acp.feedItems[existingIdx] = item
        } else {
            if acp.replayingHistory {
                acp.replay.tools.append((itemID, .init(name: name, args: args)))
            }
            let formattedArgs = Self.formatToolArguments(args, toolName: name, hasDiff: extracted.diffNew != nil)
            let item = AgentFeedItem(
                id: itemID,
                kind: isBackground ? .background : .tool,
                text: name,
                title: title,
                subtitle: subtitle.isEmpty ? nil : subtitle,
                toolKind: toolKind.isEmpty ? nil : toolKind,
                toolStatus: status,
                diffOld: extracted.diffOld,
                diffNew: extracted.diffNew,
                diffPath: extracted.diffPath,
                output: extracted.output,
                outputFile: extracted.outputFile,
                outputTruncated: extracted.outputTruncated,
                outputTotalChars: extracted.outputTotalChars,
                outputFileBytes: extracted.outputFileBytes,
                arguments: formattedArgs,
                timestamp: stamp.date,
                timestampKnown: stamp.known
            )
            appendAgyFeedItem(acp, item)
        }

        if let i = acp.feedItems.lastIndex(where: { $0.id == itemID }) {
            if !args.isEmpty { acp.feedItems[i].measure(args) }
            if let text = extracted.fullOutput ?? extracted.output { acp.feedItems[i].outputBytes = text.utf8.count }
            if let code = object(update["rawOutput"])["exit_code"] as? Int { acp.feedItems[i].exitCode = code }
            if !acp.replayingHistory, !callID.isEmpty {
                if status == .completed || status == .failed || status == .cancelled {
                    let end = Date()
                    if let ms = acp.finishTool(callID, at: end) {
                        acp.feedItems[i].durationMs = ms
                        acp.feedItems[i].completedAt = end
                    }
                    if acp.sandboxRequests.remove(callID) != nil { acp.feedItems[i].bypassRequested = true }
                    if let verdict = acp.decisions.removeValue(forKey: callID) { acp.feedItems[i].decision = verdict }
                    ledger(id).tool(itemID, acp.feedItems[i].text)
                } else if acp.toolClocks[callID] == nil { acp.toolClocks[callID] = Date() }
            }
        }
        if !acp.replayingHistory, !callID.isEmpty {
            let finished = status == .completed || status == .failed || status == .cancelled
            if finished {
                acp.runningTools.removeValue(forKey: callID)
                acp.backgroundTools.remove(callID)
            } else {
                acp.runningTools[callID] = Self.runningToolStatusLabel(name: name, title: title)
                if isBackground { acp.backgroundTools.insert(callID) }
            }
            if acp.backgroundTools.isEmpty {
                claudeBackgroundTasks[id] = nil
            } else {
                claudeBackgroundTasks[id] = Array(repeating: "Antigravity task", count: acp.backgroundTools.count)
            }
            acp.activeStatus = acp.runningTools.values.first ?? (acp.activePromptIDs.isEmpty ? nil : "Working…")
            hibernationRecheck(id)
        }
        scheduleAgyFeedFlush(id, acp: acp)
    }

    private func noteAgyCompaction(_ id: String, acp: AgyACPSession, previousTokens: Int, newTokens: Int?) {
        if let index = state.sessions.firstIndex(where: { $0.id == id }) {
            let threadID = state.sessions[index].threadID
            forgetDeliveredContext(threadID: threadID)
            forgetContext(index)
        }
        let subtitle: String?
        if let newTokens {
            subtitle = Self.formatCompactionSubtitle(previousTokens: previousTokens, newTokens: newTokens)
        } else {
            subtitle = nil
        }
        callLedgers[id]?.resetSegment()
        var item = AgentFeedItem(kind: .compaction, title: "Context compacted", subtitle: subtitle, timestampKnown: true)
        item.compactionReason = acp.expectingCompaction || newTokens == nil ? "manual request" : "inferred from usage drop"
        if let newTokens {
            acp.pendingCompaction = nil
            acp.peakContextTokens = newTokens
        } else {
            acp.pendingCompaction = AgyACPSession.PendingCompaction(itemID: item.id, previousTokens: previousTokens)
            acp.peakContextTokens = 0
        }
        appendAgyFeedItem(acp, item)
        flushAgyFeed(id, acp: acp)
    }

    nonisolated static func formatCompactionSubtitle(previousTokens: Int, newTokens: Int) -> String? {
        guard previousTokens > 0, newTokens > 0 else { return nil }
        if previousTokens >= 1_000, newTokens >= 1_000 {
            return "\(previousTokens / 1_000)k → \(newTokens / 1_000)k tokens"
        }
        return "\(previousTokens) → \(newTokens) tokens"
    }

    // MARK: - Native Permission Handling & Approval Rules

    private func agyAllowRules() -> [AgyApprovalRule] {
        agyAllowRulesCache.rules(at: agySettingsURL)
    }

    private func activeAgyRules(_ id: String) -> [AgyApprovalRule] {
        (agySessionRules[id] ?? []) + (state.settings.agyApprovalRules ?? []) + agyAllowRules()
    }

    private func agyDenyRules() -> [AgyApprovalRule] {
        agyDenyRulesCache.rules(at: agySettingsURL)
    }

    func handleAgyPermissionRequest(_ id: String, acp: AgyACPSession, wireID: Any, params: Object) {
        let toolCall = object(params["toolCall"])
        let toolCallID = string(toolCall["toolCallId"])
        let toolName = string(toolCall["name"])
        let args = object(toolCall["args"]).isEmpty ? object(toolCall["rawInput"]) : object(toolCall["args"])
        let options = params["options"] as? [Object] ?? []
        let allowOptionID = options.first { string($0["kind"]).hasPrefix("allow") }.map { string($0["optionId"]) } ?? "allow"
        let denyOptionID = options.first { string($0["kind"]).hasPrefix("reject") }.map { string($0["optionId"]) } ?? "deny"

        if args["BypassSandbox"] as? Bool == true, !toolCallID.isEmpty { acp.sandboxRequests.insert(toolCallID) }
        let review = object(object(object(params["_meta"])["antigravity"])["autoReview"])
        func replySelected(_ optionID: String, source: String) {
            acp.decided(toolCallID, FeedDecision(optionID == allowOptionID ? "Allowed" : "Denied", source: source, reason: review["reason"] as? String))
            try? acp.client.respond(id: wireID, result: ["outcome": ["outcome": "selected", "optionId": optionID]])
        }

        // 1. Auto-approve ymux's own per-session Streamable HTTP MCP server (<1 ms, zero popups).
        if toolName == "call_mcp_tool", string(args["ServerName"]) == acp.mcpServerName {
            replySelected(allowOptionID, source: "ymux MCP")
            return
        }

        // 2. Enforce read-only sessions strictly at the ACP permission gate (never bypassed by auto-approve).
        if state.sessions.first(where: { $0.id == id })?.readOnly == true {
            if Self.agyReadOnlyAllowedTools.contains(toolName) {
                replySelected(allowOptionID, source: "Read-only guard")
            } else {
                replySelected(denyOptionID, source: "Read-only guard")
                appendAgyFeedItem(acp, AgentFeedItem(kind: .status, text: "Blocked \(toolName) in read-only mode.", title: "Read-only guard", timestampKnown: true))
                scheduleAgyFeedFlush(id, acp: acp)
            }
            return
        }

        // 3. Respect explicit `permissions.deny` rules in Antigravity's settings.json:
        //    never auto-approve via `agyAutoApprove` or allow rules when a deny rule matches.
        let explicitlyDenied = AgyApprovalRule.matchesAnyDeny(agyDenyRules(), toolName: toolName, args: args)

        // 4. Auto-approve all non-read-only, non-denied tool calls when `agyAutoApprove` is enabled.
        if !explicitlyDenied && state.settings.autoApprovesAgy {
            replySelected(allowOptionID, source: "Auto-approve")
            return
        }

        // 5. Auto-approve if session, ymux or Antigravity settings rules cover the call
        //    (including chained commands where every segment matches an allowed rule).
        let activeRules = activeAgyRules(id)
        if !explicitlyDenied && AgyApprovalRule.matchesAny(activeRules, toolName: toolName, args: args) {
            replySelected(allowOptionID, source: "Rule")
            return
        }

        // 6. Escalate as a structured provider-agnostic native approval in Needs you / Inbox / Discussion.
        let key = "agy:\(id):\(toolCallID.isEmpty ? UUID().uuidString : toolCallID)"
        acp.approvalStarts[toolCallID] = Date()
        acp.pendingPermissions[key] = AgyACPSession.PendingPermission(
            id: key,
            wireID: wireID,
            toolCallID: toolCallID,
            toolName: toolName,
            args: args,
            allowOptionID: allowOptionID,
            denyOptionID: denyOptionID
        )

        let (title, subtitle) = Self.formatToolPresentation(name: toolName, args: args, fallbackTitle: string(toolCall["title"]))
        let (suggestions, chainedWarning) = AgyApprovalRule.suggestions(toolName: toolName, args: args, existingRules: activeRules)
        let autoReview = object(object(object(params["_meta"])["antigravity"])["autoReview"])
        let reviewReason = string(autoReview["reason"])
        let triggerType = string(object(autoReview["trigger"])["type"])
        let reason: String
        if !reviewReason.isEmpty {
            reason = reviewReason
        } else if toolName == "run_command", args["BypassSandbox"] as? Bool == true {
            reason = "Command requests running outside the sandbox."
        } else if !triggerType.isEmpty {
            reason = "Antigravity requested confirmation (\(triggerType.replacingOccurrences(of: "_", with: " ")))."
        } else {
            reason = "Antigravity requested confirmation before running this tool."
        }

        var attentionParams: Object = [
            "toolName": toolName,
            "toolTitle": title,
            "toolKind": string(toolCall["kind"]),
            "tool": subtitle.isEmpty ? title : "\(title): \(subtitle)",
            "reason": reason,
            "supportsRuleBuilder": true,
            "suggestions": suggestions.map { suggestion -> Object in
                var item: Object = ["id": suggestion.id, "label": suggestion.label, "pattern": suggestion.pattern]
                item["patterns"] = suggestion.patterns
                return item
            },
            "options": [
                ["id": "allow_once", "label": "Allow once", "style": "primary"] as Object,
                ["id": "deny", "label": "Deny", "style": "destructive"] as Object
            ]
        ]
        if let chainedWarning { attentionParams["chainedWarning"] = chainedWarning }
        if toolName == "run_command" {
            attentionParams["command"] = string(args["CommandLine"])
            attentionParams["bypassSandbox"] = args["BypassSandbox"] as? Bool ?? false
        } else if ["write_file", "edit_file", "read_file"].contains(toolName) {
            let path = [string(args["Path"]), string(args["TargetFile"]), string(args["AbsolutePath"])].first { !$0.isEmpty } ?? ""
            if !path.isEmpty { attentionParams["path"] = path }
        } else if toolName == "call_mcp_tool" {
            attentionParams["mcpServer"] = string(args["ServerName"])
            attentionParams["mcpTool"] = string(args["ToolName"])
        }

        attention.removeAll { $0.id == key }
        attention.append(Attention(id: key, wireID: key, method: "agy/requestPermission", params: attentionParams, sessionID: id, generation: 0))
        enqueueUpdate(from: id, kind: "Needs human input", detail: "Approval requested: \(string(attentionParams["tool"]))")
        acp.activeStatus = "Waiting for approval…"
        flushAgyFeed(id, acp: acp)
        saveUI()
    }

    func answerAgyPermission(_ request: Attention, response: Object) throws {
        let id = request.sessionID
        guard let acp = agyACPSessions[id], let pending = acp.pendingPermissions[request.id] else {
            throw YmuxError.message("This approval request is no longer active.")
        }
        let decision = string(response["decision"]).lowercased()
        let isAllow = ["allow", "allow_once", "allow_session", "allow_forever", "accept", "approve"].contains(decision)
        let addedForever = decision == "allow_forever"
        let saving = addedForever || decision == "allow_session"
        if saving {
            let raw: [String]
            if let rules = response["rules"] {
                guard let patterns = rules as? [String], !patterns.isEmpty else { throw YmuxError.message("Expected approval rules.") }
                raw = patterns
            } else if let rule = response["rule"] {
                guard let pattern = rule as? String else { throw YmuxError.message("Expected an approval rule.") }
                raw = [pattern]
            } else {
                // Legacy clients may omit the rule. Never infer a batch on their behalf.
                raw = [AgyApprovalRule.suggestions(toolName: pending.toolName, args: pending.args).items.first?.pattern ?? ""]
            }
            let patterns = raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard patterns.allSatisfy(AgyApprovalRule.isValid) else { throw YmuxError.message("Invalid approval rule syntax.") }
            for pattern in patterns {
                if addedForever {
                    try addAgyApprovalRule(pattern: pattern)
                } else if agySessionRules[id]?.contains(where: { $0.pattern == pattern }) != true {
                    agySessionRules[id, default: []].append(AgyApprovalRule(pattern: pattern))
                }
            }
        }

        try acp.client.respond(id: pending.wireID, result: [
            "outcome": ["outcome": "selected", "optionId": isAllow ? pending.allowOptionID : pending.denyOptionID]
        ])
        acp.decided(pending.toolCallID, FeedDecision(decision, source: "User", reason: request.params["reason"] as? String))
        acp.pendingPermissions.removeValue(forKey: request.id)
        attention.removeAll { $0.id == request.id }
        if !attention.contains(where: { $0.sessionID == id }) {
            state.supervisorUpdates?.removeAll { $0.sourceID == id && $0.kind == "Needs human input" && $0.delivery == "pending" }
        }

        // If a rule was just saved, immediately auto-approve any other queued approvals now covered
        // by the session's active rules (supporting multi-rule chained command matches while still
        // respecting read-only sessions and explicit `permissions.deny` rules).
        var cascadedSessionIDs: Set<String> = []
        if saving {
            let denyRules = agyDenyRules()
            let scopeIDs = addedForever ? Array(agyACPSessions.keys) : [id]
            for sid in scopeIDs {
                guard state.sessions.first(where: { $0.id == sid })?.readOnly != true,
                      let sessionACP = agyACPSessions[sid] else { continue }
                let activeRules = activeAgyRules(sid)
                let matches = sessionACP.pendingPermissions.values.filter { pending in
                    !AgyApprovalRule.matchesAnyDeny(denyRules, toolName: pending.toolName, args: pending.args)
                        && AgyApprovalRule.matchesAny(activeRules, toolName: pending.toolName, args: pending.args)
                }
                guard !matches.isEmpty else { continue }
                for matched in matches {
                    sessionACP.decided(matched.toolCallID, FeedDecision("Allowed", source: "Rule"))
                    sessionACP.pendingPermissions.removeValue(forKey: matched.id)
                    try? sessionACP.client.respond(id: matched.wireID, result: [
                        "outcome": ["outcome": "selected", "optionId": matched.allowOptionID]
                    ])
                    attention.removeAll { $0.id == matched.id }
                }
                if !attention.contains(where: { $0.sessionID == sid }) {
                    state.supervisorUpdates?.removeAll { $0.sourceID == sid && $0.kind == "Needs human input" && $0.delivery == "pending" }
                }
                sessionACP.activeStatus = sessionACP.pendingPermissions.isEmpty
                    ? (sessionACP.runningTools.values.first ?? (sessionACP.activePromptIDs.isEmpty ? nil : "Working…"))
                    : "Waiting for approval…"
                cascadedSessionIDs.insert(sid)
            }
        }

        acp.activeStatus = acp.pendingPermissions.isEmpty
            ? (acp.runningTools.values.first ?? (acp.activePromptIDs.isEmpty ? nil : "Working…"))
            : "Waiting for approval…"
        flushAgyFeed(id, acp: acp)
        for sid in cascadedSessionIDs where sid != id {
            if let sessionACP = agyACPSessions[sid] {
                flushAgyFeed(sid, acp: sessionACP)
            }
        }
        saveUI()
    }

    /// Toggles automatic approval for Antigravity ACP tool calls in non-read-only sessions.
    /// When enabled, immediately auto-approves queued pending permissions across all live
    /// non-read-only Antigravity sessions (still respecting explicit `permissions.deny` rules).
    public func setAgyAutoApprove(_ enabled: Bool) throws {
        let previous = state.settings.agyAutoApprove
        state.settings.agyAutoApprove = enabled
        do {
            try persist("agy.auto_approve_changed")
        } catch {
            state.settings.agyAutoApprove = previous
            throw error
        }

        guard enabled else { return }
        let denyRules = agyDenyRules()
        var touchedSessions: [String] = []
        for (sid, sessionACP) in agyACPSessions {
            guard state.sessions.first(where: { $0.id == sid })?.readOnly != true,
                  !sessionACP.pendingPermissions.isEmpty else { continue }
            let approvable = sessionACP.pendingPermissions.values.filter { pending in
                !AgyApprovalRule.matchesAnyDeny(denyRules, toolName: pending.toolName, args: pending.args)
            }
            guard !approvable.isEmpty else { continue }
            for item in approvable {
                sessionACP.decided(item.toolCallID, FeedDecision("Allowed", source: "Auto-approve"))
                sessionACP.pendingPermissions.removeValue(forKey: item.id)
                try? sessionACP.client.respond(id: item.wireID, result: [
                    "outcome": ["outcome": "selected", "optionId": item.allowOptionID]
                ])
                attention.removeAll { $0.id == item.id }
            }
            if !attention.contains(where: { $0.sessionID == sid }) {
                state.supervisorUpdates?.removeAll { $0.sourceID == sid && $0.kind == "Needs human input" && $0.delivery == "pending" }
            }
            sessionACP.activeStatus = sessionACP.pendingPermissions.isEmpty
                ? (sessionACP.runningTools.values.first ?? (sessionACP.activePromptIDs.isEmpty ? nil : "Working…"))
                : "Waiting for approval…"
            touchedSessions.append(sid)
        }
        for sid in touchedSessions {
            if let sessionACP = agyACPSessions[sid] {
                flushAgyFeed(sid, acp: sessionACP)
            }
        }
        if !touchedSessions.isEmpty {
            try? persist("agy.auto_approve_flushed")
        }
    }

    private func rejectAllPendingAgyPermissions(_ id: String, acp: AgyACPSession) {
        let pending = Array(acp.pendingPermissions.values)
        acp.pendingPermissions.removeAll()
        for item in pending {
            try? acp.client.respond(id: item.wireID, result: [
                "outcome": ["outcome": "selected", "optionId": item.denyOptionID]
            ])
        }
        clearAgyAttention(id)
    }

    // MARK: - Persistent Approval Rules Management (Settings + settings.json Sync)

    @discardableResult
    public func addAgyApprovalRule(pattern rawPattern: String) throws -> AgyApprovalRule {
        let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AgyApprovalRule.isValid(pattern) else {
            throw YmuxError.message("Invalid approval rule format. Use command(...), mcp(server/tool), write_file(...), edit_file(...), or read_file(...).")
        }
        if let existing = (state.settings.agyApprovalRules ?? []).first(where: { $0.pattern == pattern }) {
            return existing
        }
        var synced = false
        if let settingsRule = AgyApprovalRule(pattern: pattern).agySettingsRule {
            synced = (try? AgySettingsSync.addAllowRule(settingsRule, to: agySettingsURL)) != nil
        }
        let rule = AgyApprovalRule(pattern: pattern, syncedToSettings: synced)
        var list = state.settings.agyApprovalRules ?? []
        list.append(rule)
        state.settings.agyApprovalRules = list
        try persist("agy.approval_rule_added")
        return rule
    }

    public func removeAgyApprovalRule(id ruleID: String) throws {
        guard var list = state.settings.agyApprovalRules,
              let idx = list.firstIndex(where: { $0.id == ruleID }) else { return }
        let removed = list.remove(at: idx)
        state.settings.agyApprovalRules = list.isEmpty ? nil : list
        if removed.syncedToSettings, let settingsRule = removed.agySettingsRule {
            _ = try? AgySettingsSync.removeAllowRule(settingsRule, from: agySettingsURL)
        }
        try persist("agy.approval_rule_removed")
    }

    // MARK: - Feed Buffering & Formatting Helpers

    private func appendAgyFeedItem(_ acp: AgyACPSession, _ item: AgentFeedItem) {
        acp.feedItems.append(item)
        if acp.feedItems.count > Self.agyFeedItemLimit {
            acp.feedItems.removeFirst(acp.feedItems.count - Self.agyFeedItemLimit)
        }
    }

    func scheduleAgyFeedFlush(_ id: String, acp: AgyACPSession) {
        guard !acp.replayingHistory else { return }
        guard acp.feedFlushTask == nil else { return }
        acp.feedFlushTask = Task { @MainActor [weak self, weak acp] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let self, let acp, self.agyACPSessions[id] === acp else { return }
            acp.feedFlushTask = nil
            self.flushAgyFeed(id, acp: acp)
        }
    }

    private func flushAgyFeed(_ id: String, acp: AgyACPSession) {
        acp.feedFlushTask?.cancel()
        acp.feedFlushTask = nil
        liveOutput.setFeed(acp.feedItems, steps: acp.steps, activeStatus: .some(acp.activeStatus), for: id)
    }

    private static func parseToolStatus(_ raw: String) -> AgentFeedItem.ToolStatus {
        switch raw.lowercased() {
        case "pending": return .pending
        case "in_progress", "running": return .inProgress
        case "completed", "done": return .completed
        case "failed", "error": return .failed
        case "cancelled", "canceled": return .cancelled
        default: return .inProgress
        }
    }

    private static func parseStepStatus(_ raw: String) -> AgentFeedStep.Status {
        switch raw.lowercased() {
        case "done", "completed": return .done
        case "in_progress", "inprogress", "running": return .inProgress
        case "skipped": return .skipped
        case "failed", "error": return .failed
        default: return .pending
        }
    }

    private static func formatToolPresentation(name: String, args: Object, fallbackTitle: String) -> (title: String, subtitle: String) {
        switch name {
        case "run_command":
            let summary = string(args["toolSummary"])
            let cmd = string(args["CommandLine"])
            return (summary.isEmpty ? "Run command" : summary, cmd)
        case "read_file", "write_file", "edit_file":
            let path = [string(args["Path"]), string(args["TargetFile"]), string(args["AbsolutePath"])].first { !$0.isEmpty } ?? ""
            let base = path.isEmpty ? fallbackTitle : URL(fileURLWithPath: path).lastPathComponent
            let verb = name == "read_file" ? "Read" : name == "write_file" ? "Write" : "Edit"
            return ("\(verb) \(base)", path)
        case "call_mcp_tool":
            let tool = string(args["ToolName"])
            let server = string(args["ServerName"])
            return (tool.isEmpty ? (fallbackTitle.isEmpty ? "MCP tool" : fallbackTitle) : tool, server)
        case "invoke_subagent":
            let role = string(args["Role"])
            let typeName = string(args["TypeName"])
            return (role.isEmpty ? "Subagent (\(typeName))" : role, typeName)
        case "schedule":
            let prompt = string(args["Prompt"])
            return ("Scheduled task", String(prompt.prefix(120)))
        case "search_web":
            return ("Web search", string(args["query"]))
        default:
            let clean = fallbackTitle.isEmpty ? (name.isEmpty ? "Tool" : name) : fallbackTitle
            return (clean, "")
        }
    }

    private static func runningToolStatusLabel(name: String, title: String) -> String {
        switch name {
        case "run_command": return "Running command…"
        case "edit_file", "write_file": return "Editing \(title.replacingOccurrences(of: "Edit ", with: "").replacingOccurrences(of: "Write ", with: ""))…"
        case "read_file": return "Reading file…"
        case "invoke_subagent": return "Running \(title)…"
        case "call_mcp_tool": return "Running \(title)…"
        default: return title.isEmpty ? "Running tool…" : "\(title)…"
        }
    }

    package struct ExtractedToolContent: Equatable {
        package var diffPath: String?
        package var diffOld: String?
        package var diffNew: String?
        package var output: String?
        package var fullOutput: String?
        package var outputFile: String?
        package var outputTruncated: Bool?
        package var outputTotalChars: Int?
        package var outputFileBytes: Int?
    }

    /// Validates a `file:///` URI string and returns its normalized absolute POSIX path.
    static func validatedFileURIPath(_ raw: String) -> String? {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = candidate.last, ".,;:!?)']>\"".contains(last) {
            candidate.removeLast()
        }
        guard candidate.lowercased().hasPrefix("file:///"),
              let url = GoalArtifact.validatedURL(candidate),
              let path = LedgerMarkdown.fileLinkPath(url),
              let normalized = LedgerMarkdown.normalizedFileLinkPath(path) else { return nil }
        return normalized
    }

    private static let fileURIRegex = try! NSRegularExpression(pattern: #"(?i)file:///[^\s<>\"'`]+"#)

    /// Extracts an output file path from tool text only when it is either an explicit
    /// Antigravity output/truncation notice or an `.system_generated/` path, avoiding
    /// false positives when `read_file` returns source code mentioning `file:///...`.
    static func extractOutputFilePath(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = validatedFileURIPath(trimmed),
           trimmed.lowercased().hasPrefix("file:///"),
           !trimmed.contains(where: \.isWhitespace) {
            return direct
        }
        let ns = text as NSString
        let matches = fileURIRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for match in matches {
            let rawURI = ns.substring(with: match.range)
            guard let path = validatedFileURIPath(rawURI) else { continue }
            if AgyToolOutputFiles.isAgyGeneratedOutputPath(path) {
                return path
            }
            let prefixStart = max(0, match.range.location - 80)
            let prefix = ns.substring(with: NSRange(location: prefixStart, length: match.range.location - prefixStart)).lowercased()
            let outputPhrases = [
                "saved to:", "in a file at ", "output stored at ",
                "full output in ", "written to ", "logs are available at:"
            ]
            if outputPhrases.contains(where: { prefix.contains($0) }) {
                return path
            }
        }
        return nil
    }

    private static func collectContentEntries(
        _ entries: [Object],
        diffPath: inout String?,
        diffOld: inout String?,
        diffNew: inout String?,
        texts: inout [String],
        outputFile: inout String?,
        resourceNotes: inout [String]
    ) {
        func handleResourceLink(_ obj: Object) {
            let uri = string(obj["uri"])
            if outputFile == nil, let path = validatedFileURIPath(uri) {
                outputFile = path
            }
            let title = string(obj["title"])
            let desc = string(obj["description"])
            let name = string(obj["name"])
            if !title.isEmpty { resourceNotes.append(title) }
            else if !desc.isEmpty { resourceNotes.append(desc) }
            else if !uri.isEmpty { resourceNotes.append(name.isEmpty ? uri : "\(name): \(uri)") }
        }

        func handleEmbeddedResource(_ obj: Object) {
            let resource = object(obj["resource"])
            let uri = string(resource["uri"])
            if outputFile == nil, let path = validatedFileURIPath(uri) {
                outputFile = path
            }
            let text = string(resource["text"])
            if !text.isEmpty { texts.append(text) }
            else if !uri.isEmpty { resourceNotes.append("Resource: \(uri)") }
        }

        for entry in entries {
            let type = string(entry["type"])
            switch type {
            case "diff":
                diffPath = string(entry["path"]).isEmpty ? nil : string(entry["path"])
                diffOld = entry["oldText"] as? String
                diffNew = entry["newText"] as? String
            case "content":
                let inner = object(entry["content"])
                let innerType = string(inner["type"])
                if innerType == "resource_link" {
                    handleResourceLink(inner)
                } else if innerType == "resource" {
                    handleEmbeddedResource(inner)
                } else {
                    let t = string(inner["text"])
                    if !t.isEmpty { texts.append(t) }
                }
            case "text":
                let t = string(entry["text"])
                if !t.isEmpty { texts.append(t) }
            case "resource_link":
                handleResourceLink(entry)
            case "resource":
                handleEmbeddedResource(entry)
            default:
                let t = string(entry["text"])
                if !t.isEmpty { texts.append(t) }
            }
        }
    }

    private nonisolated static func prettyJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8), !str.isEmpty else { return nil }
        return str
    }

    /// Parses an optional protocol-supplied timestamp from an ACP `session/update` payload.
    /// Returns `nil` when absent (standard `agy acp` `session/load` replays omit timestamps).
    package nonisolated static func parseAgyUpdateTimestamp(_ update: Object) -> Date? {
        let meta = object(update["_meta"])
        let candidates: [Any?] = [
            update["timestamp"],
            update["createdAt"],
            update["created_at"],
            meta["timestamp"],
            object(meta["antigravity"])["timestamp"]
        ]
        for raw in candidates {
            guard let raw else { continue }
            if let str = raw as? String, !str.isEmpty {
                let frac = ISO8601DateFormatter()
                frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let d = frac.date(from: str) { return d }
                if let d = ISO8601DateFormatter().date(from: str) { return d }
            } else {
                let val = HostAPI.JSONValue(any: raw)
                if case .number(let n) = val, n > 1_000_000_000 {
                    // Accept Unix seconds (~1e9) or milliseconds (~1e12).
                    let seconds = n > 1_000_000_000_000 ? n / 1000.0 : n
                    return Date(timeIntervalSince1970: seconds)
                }
            }
        }
        return nil
    }

    package nonisolated static func resolveAgyUpdateTimestamp(_ update: Object, replayingHistory: Bool, now: Date = Date()) -> (date: Date, known: Bool) {
        if let parsed = parseAgyUpdateTimestamp(update) {
            return (parsed, true)
        }
        if replayingHistory {
            return (now, false)
        }
        return (now, true)
    }

    private nonisolated static let agyPreferredArgOrder: [String] = [
        "CommandLine", "toolSummary", "BypassSandbox", "WaitMsBeforeAsync", "NotificationTimeoutSeconds", "IsDaemon",
        "Path", "TargetFile", "AbsolutePath", "StartLine", "EndLine", "ByteOffset", "Overwrite", "Append",
        "ServerName", "ToolName", "Arguments",
        "query", "domain",
        "Role", "TypeName", "Model", "Workspace", "Prompt",
        "Action", "TaskId", "Input",
        "DurationSeconds", "CronExpression", "MaxIterations", "TimerCondition", "ExactTiming"
    ]

    private nonisolated static let agyEditBodyArgKeys: Set<String> = [
        "Content", "Target", "Replacement", "oldText", "newText", "Edits"
    ]

    private nonisolated static let agySingleArgLimit = 3_500

    /// Formats ACP tool call `args` / `rawInput` into a readable, bounded representation suitable
    /// for feed snapshots and `⌘F` search. Returns `nil` when `args` is empty so argumentless
    /// tools are never falsely marked expandable.
    package nonisolated static func formatToolArguments(_ args: Object, toolName: String, hasDiff: Bool = false) -> String? {
        guard !args.isEmpty else { return nil }
        let isEditTool = toolName == "edit_file" || toolName == "write_file" || hasDiff
        let rank: [String: Int] = Dictionary(uniqueKeysWithValues: agyPreferredArgOrder.enumerated().map { ($0.element, $0.offset) })
        let sortedKeys = args.keys.sorted { a, b in
            let ra = rank[a] ?? Int.max
            let rb = rank[b] ?? Int.max
            if ra != rb { return ra < rb }
            return a < b
        }

        var lines: [String] = []
        for key in sortedKeys {
            guard let rawVal = args[key] else { continue }
            let val = HostAPI.JSONValue(any: rawVal)
            if case .null = val { continue }

            // Avoid duplicating huge edit/write file bodies in snapshots (especially when a diff exists).
            if isEditTool && agyEditBodyArgKeys.contains(key) {
                if case .string(let text) = val {
                    let threshold = hasDiff ? 200 : 500
                    if text.count > threshold {
                        let lineCount = text.split(separator: "\n", omittingEmptySubsequences: false).count
                        let suffix = hasDiff ? " — shown in diff" : " omitted"
                        lines.append("\(key): <\(FeedFormatting.formatCount(text.count)) chars, \(FeedFormatting.formatCount(lineCount)) line\(lineCount == 1 ? "" : "s")\(suffix)>")
                        continue
                    }
                } else if case .array(let arr) = val, key == "Edits" {
                    let serializedLen = prettyJSON(rawVal)?.count ?? 0
                    let threshold = hasDiff ? 250 : 600
                    if serializedLen > threshold {
                        let suffix = hasDiff ? " — shown in diff" : ""
                        lines.append("\(key): <\(arr.count) edit\(arr.count == 1 ? "" : "s"), \(FeedFormatting.formatCount(serializedLen)) chars\(suffix)>")
                        continue
                    }
                }
            }

            switch val {
            case .null:
                continue
            case .bool(let b):
                lines.append("\(key): \(b ? "true" : "false")")
            case .number(let n):
                if n.rounded() == n && abs(n) < 1e15 {
                    lines.append("\(key): \(Int(n))")
                } else {
                    lines.append("\(key): \(n)")
                }
            case .string(let rawStr):
                let normalized = rawStr.replacingOccurrences(of: "\r\n", with: "\n")
                let clipped: String
                if normalized.count > agySingleArgLimit {
                    clipped = String(normalized.prefix(agySingleArgLimit)) + "… (truncated, \(FeedFormatting.formatCount(normalized.count)) chars total)"
                } else {
                    clipped = normalized
                }
                if clipped.contains("\n") {
                    let indented = clipped
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .map { "  " + $0 }
                        .joined(separator: "\n")
                    lines.append("\(key):\n\(indented)")
                } else {
                    lines.append("\(key): \(clipped)")
                }
            case .object(let dict):
                if dict.isEmpty {
                    lines.append("\(key): {}")
                } else if let json = prettyJSON(rawVal) {
                    let clipped = json.count > agySingleArgLimit
                        ? String(json.prefix(agySingleArgLimit)) + "\n… (truncated, \(FeedFormatting.formatCount(json.count)) chars total)"
                        : json
                    lines.append("\(key): \(clipped)")
                }
            case .array(let arr):
                if arr.isEmpty {
                    lines.append("\(key): []")
                } else if let json = prettyJSON(rawVal) {
                    let clipped = json.count > agySingleArgLimit
                        ? String(json.prefix(agySingleArgLimit)) + "\n… (truncated, \(FeedFormatting.formatCount(json.count)) chars total)"
                        : json
                    lines.append("\(key): \(clipped)")
                }
            }
        }

        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        if joined.count > agyToolArgumentsLimit {
            return String(joined.prefix(agyToolArgumentsLimit)) + "\n… (truncated, \(FeedFormatting.formatCount(joined.count)) chars total)"
        }
        return joined
    }

    package static func extractToolContent(_ update: Object) -> ExtractedToolContent {
        var diffPath: String?
        var diffOld: String?
        var diffNew: String?
        var texts: [String] = []
        var outputFile: String?
        var resourceNotes: [String] = []

        if let contents = update["content"] as? [Object] {
            collectContentEntries(
                contents,
                diffPath: &diffPath,
                diffOld: &diffOld,
                diffNew: &diffNew,
                texts: &texts,
                outputFile: &outputFile,
                resourceNotes: &resourceNotes
            )
        }

        if let rawStr = update["rawOutput"] as? String {
            if outputFile == nil, let path = extractOutputFilePath(from: rawStr) {
                outputFile = path
            }
            if texts.isEmpty, !rawStr.isEmpty {
                // If rawOutput is solely a file:// URI already captured as outputFile, don't
                // mask disk preview reading by treating the bare URI as inline text output.
                if outputFile == nil || validatedFileURIPath(rawStr) == nil {
                    texts.append(rawStr)
                }
            }
        } else if let rawObj = update["rawOutput"] as? Object, !rawObj.isEmpty {
            if let nested = rawObj["content"] as? [Object] {
                collectContentEntries(
                    nested,
                    diffPath: &diffPath,
                    diffOld: &diffOld,
                    diffNew: &diffNew,
                    texts: &texts,
                    outputFile: &outputFile,
                    resourceNotes: &resourceNotes
                )
            }
            if texts.isEmpty {
                for key in ["output", "text", "result", "error", "message"] {
                    let candidate = string(rawObj[key])
                    if !candidate.isEmpty {
                        if outputFile == nil, let path = extractOutputFilePath(from: candidate) {
                            outputFile = path
                        }
                        if outputFile == nil || validatedFileURIPath(candidate) == nil {
                            texts.append(candidate)
                        }
                        break
                    }
                }
            }
            if texts.isEmpty && outputFile == nil && diffNew == nil, let json = prettyJSON(rawObj) {
                texts.append(json)
            }
        } else if let rawArr = update["rawOutput"] as? [Any], !rawArr.isEmpty {
            if let objArr = rawArr as? [Object] {
                collectContentEntries(
                    objArr,
                    diffPath: &diffPath,
                    diffOld: &diffOld,
                    diffNew: &diffNew,
                    texts: &texts,
                    outputFile: &outputFile,
                    resourceNotes: &resourceNotes
                )
            }
            if texts.isEmpty && outputFile == nil, let json = prettyJSON(rawArr) {
                texts.append(json)
            }
        }

        var normalizedTexts = texts.map { $0.replacingOccurrences(of: "\r\n", with: "\n") }
        if outputFile == nil {
            for t in normalizedTexts {
                if let path = extractOutputFilePath(from: t) {
                    outputFile = path
                    break
                }
            }
        }

        var outputFileBytes: Int?
        var outputTruncated: Bool?
        var outputTotalChars: Int?
        var fullOutput: String?
        var loadedFromDisk = false

        if normalizedTexts.isEmpty, let file = outputFile {
            if let disk = AgyToolOutputFiles.readBoundedPreview(at: file, maxChars: agyToolOutputLimit) {
                loadedFromDisk = true
                if !disk.preview.isEmpty {
                    normalizedTexts.append(disk.preview)
                }
                outputFileBytes = disk.totalBytes
                if disk.truncated { outputTruncated = true }
            } else {
                outputTruncated = true
                if !resourceNotes.isEmpty {
                    normalizedTexts.append(resourceNotes.joined(separator: "\n"))
                } else {
                    normalizedTexts.append("Output saved to \(URL(fileURLWithPath: file).lastPathComponent)")
                }
            }
        } else if normalizedTexts.isEmpty, !resourceNotes.isEmpty {
            normalizedTexts.append(resourceNotes.joined(separator: "\n"))
        } else if let file = outputFile {
            outputFileBytes = AgyToolOutputFiles.regularFileSize(at: file)
        }

        let joined = normalizedTexts.joined(separator: "\n")
        if outputFile != nil, !loadedFromDisk {
            let lower = joined.lowercased()
            if lower.contains("truncated") || lower.contains("saved to") || lower.contains("stored at") {
                outputTruncated = true
            }
        }

        let clipped: String?
        if joined.isEmpty {
            clipped = nil
        } else if joined.count > agyToolOutputLimit {
            clipped = String(joined.prefix(agyToolOutputLimit))
            outputTruncated = true
            if outputFile == nil {
                outputTotalChars = joined.count
                fullOutput = joined
            }
        } else {
            clipped = joined
        }

        return ExtractedToolContent(
            diffPath: diffPath,
            diffOld: diffOld,
            diffNew: diffNew,
            output: clipped,
            fullOutput: fullOutput,
            outputFile: outputFile,
            outputTruncated: outputTruncated,
            outputTotalChars: outputTotalChars,
            outputFileBytes: outputFileBytes
        )
    }
}
