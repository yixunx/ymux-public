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
    static let maxItems = 30
    static let maxTotalBytes = 4 * 1024 * 1024

    private var order: [String] = []
    private var values: [String: String] = [:]
    private(set) var totalBytes = 0

    mutating func store(_ text: String, for itemID: String) {
        let stored: String
        if text.utf8.count > Self.maxTotalBytes {
            stored = AgyToolOutputFiles.utf8SafePrefix(Array(text.utf8.prefix(Self.maxTotalBytes)), wasTruncated: true)
        } else {
            stored = text
        }
        let storedBytes = stored.utf8.count
        if let old = values.removeValue(forKey: itemID) {
            totalBytes -= old.utf8.count
            order.removeAll { $0 == itemID }
        }
        while !order.isEmpty && (order.count >= Self.maxItems || totalBytes + storedBytes > Self.maxTotalBytes) {
            let evicted = order.removeFirst()
            if let old = values.removeValue(forKey: evicted) {
                totalBytes -= old.utf8.count
            }
        }
        order.append(itemID)
        values[itemID] = stored
        totalBytes += storedBytes
    }

    func text(for itemID: String) -> String? { values[itemID] }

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
    var replayingHistory = false
    var closing = false
    var failure: String?

    var activePromptIDs: Set<UUID> = []
    var currentTurnID: String?
    var interrupting = false
    var expectingCompaction = false

    var appliedSystemPromptDigest: String?
    var reportedModel: ModelChoice?
    var peakContextTokens = 0
    var contextWindowSize = 0

    var pendingPermissions: [String: PendingPermission] = [:]
    var runningTools: [String: String] = [:]
    var backgroundTools: Set<String> = []

    var feedItems: [AgentFeedItem] = []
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
            claudeStartProblems[id] = nil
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
            let roleTools = Self.dynamicTools(for: latest, localTasks: offersLocalTasks)
            var mcpServers: [Object] = []
            if !roleTools.isEmpty {
                mcpServers.append([
                    "type": "http",
                    "name": acp.mcpServerName,
                    "url": transport.agyMCPEndpoint(for: id),
                    "headers": [["name": "Authorization", "value": "Bearer " + transport.token]]
                ])
            }

            let context = terminalContext(latest)
            var appendText = context.text
            if latest.readOnly {
                let roNote = "READ-ONLY SESSION: Do not create, edit, or delete files, or run commands that modify state. Only read and inspect."
                appendText = appendText.isEmpty ? roNote : appendText + "\n\n" + roNote
            }
            let meta: Object = appendText.isEmpty ? [:] : ["antigravity": ["systemPrompt": ["append": appendText]]]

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
                        acp.feedItems = liveOutput.feed(for: id)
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
            acp.appliedSystemPromptDigest = context.text.isEmpty ? nil : Self.contextDigest(context.text)
            claudeStartProblems[id] = nil
            claudeLaunchFailures[id] = nil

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
            if !context.text.isEmpty {
                let digest = Self.contextDigest(context.text)
                state.sessions[index].claudeHeldContext = HeldContext(threadID: state.sessions[index].threadID, digest: digest)
                noteApplicationContext(
                    index,
                    threadID: state.sessions[index].threadID,
                    sent: .init(digest: digest, parts: context.parts, bytes: context.text.utf8.count),
                    turnID: nil,
                    viaTurn: false,
                    didSend: true
                )
            }
            try persist("agy.connected")
            flushAgyFeed(id, acp: acp)
            return acp
        } catch {
            if agyACPSessions[id] === acp {
                agyACPSessions.removeValue(forKey: id)
            }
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
        acp.activeStatus = nil
        let message: String
        if status == 0 {
            message = "Antigravity process exited."
        } else {
            let tail = stderrText.isEmpty ? "" : ": " + String(stderrText.suffix(300))
            message = "Antigravity process exited (status \(status))\(tail)"
            appendAgyFeedItem(acp, AgentFeedItem(kind: .status, text: message, title: "Disconnected"))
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
        guard let session = state.sessions.first(where: { $0.id == id && !$0.archived && $0.provider == .agy }) else {
            throw YmuxError.message("This Antigravity MCP session is no longer active.")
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
                        "content": [["type": "text", "text": "Tool '\(toolName)' is not available to this Antigravity session."]],
                        "isError": true
                    ]
                ]
            }
            let callID = "agy:\(session.threadID):\(UUID().uuidString)"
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

    private func buildAgyTurnText(_ session: Session, acp: AgyACPSession, text: String, human: Bool, verbatim: Bool) -> String {
        if verbatim { return text }
        var body = (human ? "The user submitted through ymux:\n" : "") + text
        var notes: [String] = []
        let context = terminalContext(session)
        let digest = context.text.isEmpty ? nil : Self.contextDigest(context.text)
        if !context.text.isEmpty, digest != acp.appliedSystemPromptDigest {
            notes.append(context.text)
            acp.appliedSystemPromptDigest = digest
        }
        let perPrompt = [managerInboxPrompt(session), otherManagerContext(session)].compactMap { $0 }
        notes.append(contentsOf: perPrompt)
        if !notes.isEmpty {
            body += "\n\n<ymux-application-context>\n" + notes.joined(separator: "\n\n") + "\n</ymux-application-context>"
        }
        return body
    }

    func sendAgyTurn(_ session: Session, text: String, human: Bool) async throws -> Object {
        let acp = try await ensureAgyACP(session.id)
        guard let current = state.sessions.first(where: { $0.id == session.id }), !current.archived else {
            throw YmuxError.message("Unknown session")
        }
        let turnID = UUID().uuidString
        let payloadText = buildAgyTurnText(current, acp: acp, text: text, human: human, verbatim: false)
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
        let payloadText = buildAgyTurnText(state.sessions[i], acp: acp, text: text, human: human, verbatim: false)
        startAgyPromptTask(id: id, acp: acp, threadID: state.sessions[i].threadID, turnID: turnID, visibleText: text, wireText: payloadText, isSteer: true)
        setReceipt(receipt.id, "Accepted")
        finishInboxWait(id, reason: "New input received")
        try persist("agy.steer_accepted")
        return turnID
    }

    func promptAgySession(_ id: String, text: String, steers: Bool) async throws -> HostAPI.SessionPromptOutcome {
        let acp = try await ensureAgyACP(id)
        guard let session = state.sessions.first(where: { $0.id == id }), !session.archived else {
            throw YmuxError.message("Unknown session")
        }
        if let activeTurn = session.activeTurn {
            guard steers else { throw SessionTurnRunning() }
            startAgyPromptTask(id: id, acp: acp, threadID: session.threadID, turnID: activeTurn, visibleText: text, wireText: text, isSteer: true)
            return .steered
        }
        let turnID = UUID().uuidString
        startAgyPromptTask(id: id, acp: acp, threadID: session.threadID, turnID: turnID, visibleText: text, wireText: text, isSteer: false)
        return .started
    }

    private func startAgyPromptTask(id: String, acp: AgyACPSession, threadID: String, turnID: String, visibleText: String, wireText: String, isSteer: Bool) {
        let promptID = UUID()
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
        appendAgyFeedItem(acp, AgentFeedItem(kind: .user, text: visibleText))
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

                let wasExpectingCompact = acp.expectingCompaction
                acp.expectingCompaction = false
                if wasExpectingCompact, errorMessage == nil {
                    self.noteAgyCompaction(id, acp: acp, previousTokens: acp.peakContextTokens, newTokens: nil)
                }

                acp.runningTools.removeAll()
                acp.backgroundTools.removeAll()
                acp.activeStatus = nil
                self.claudeBackgroundTasks[id] = nil
                self.rejectAllPendingAgyPermissions(id, acp: acp)

                let finalTurnID = acp.currentTurnID ?? turnID
                acp.currentTurnID = nil
                let wasInterrupted = acp.interrupting || stopReason == "cancelled"
                acp.interrupting = false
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
                    self.appendAgyFeedItem(acp, AgentFeedItem(kind: .status, text: errorMessage, title: "Error"))
                }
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
        let update = object(params["update"])
        let kind = string(update["sessionUpdate"])

        switch kind {
        case "user_message_chunk":
            let rawText = string(object(update["content"])["text"])
            guard !rawText.isEmpty else { return }
            let text = Self.stripAgyInjectedContext(rawText)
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
                appendAgyFeedItem(acp, AgentFeedItem(kind: .user, text: text))
            }
            scheduleAgyFeedFlush(id, acp: acp)

        case "agent_thought_chunk":
            let text = string(object(update["content"])["text"])
            guard !text.isEmpty else { return }
            if let thoughtID = acp.currentThoughtItemID,
               let idx = acp.feedItems.lastIndex(where: { $0.id == thoughtID }),
               idx == acp.feedItems.count - 1 {
                acp.feedItems[idx].text += text
            } else {
                let item = AgentFeedItem(kind: .thought, text: text, title: "Thinking")
                acp.currentThoughtItemID = item.id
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
                let item = AgentFeedItem(kind: .assistant, text: text)
                acp.currentAssistantItemID = item.id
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
                if let index = state.sessions.firstIndex(where: { $0.id == id }) {
                    setContext(index, tokens: used)
                }
                if !acp.replayingHistory, acp.peakContextTokens >= 20_000, used > 0,
                   Double(used) < Double(acp.peakContextTokens) * 0.55 {
                    let prev = acp.peakContextTokens
                    acp.peakContextTokens = used
                    noteAgyCompaction(id, acp: acp, previousTokens: prev, newTokens: used)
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

        if let fullOutput = extracted.fullOutput {
            acp.fullToolOutputs.store(fullOutput, for: itemID)
        }

        acp.currentThoughtItemID = nil
        acp.currentAssistantItemID = nil

        if let existingIdx = acp.feedItems.lastIndex(where: { $0.id == itemID }) {
            var item = acp.feedItems[existingIdx]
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
            acp.feedItems[existingIdx] = item
        } else {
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
                outputFileBytes: extracted.outputFileBytes
            )
            appendAgyFeedItem(acp, item)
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
            invalidateApplicationContext(index, threadID: threadID, cause: .compacted)
            forgetDeliveredContext(threadID: threadID)
            forgetContext(index)
        }
        let subtitle: String?
        if let newTokens, previousTokens > 0 {
            subtitle = "\(previousTokens / 1000)k → \(newTokens / 1000)k tokens"
        } else {
            subtitle = nil
        }
        appendAgyFeedItem(acp, AgentFeedItem(kind: .compaction, title: "Context compacted", subtitle: subtitle))
        flushAgyFeed(id, acp: acp)
    }

    // MARK: - Native Permission Handling & Approval Rules

    private func handleAgyPermissionRequest(_ id: String, acp: AgyACPSession, wireID: Any, params: Object) {
        let toolCall = object(params["toolCall"])
        let toolCallID = string(toolCall["toolCallId"])
        let toolName = string(toolCall["name"])
        let args = object(toolCall["args"]).isEmpty ? object(toolCall["rawInput"]) : object(toolCall["args"])
        let options = params["options"] as? [Object] ?? []
        let allowOptionID = options.first { string($0["kind"]).hasPrefix("allow") }.map { string($0["optionId"]) } ?? "allow"
        let denyOptionID = options.first { string($0["kind"]).hasPrefix("reject") }.map { string($0["optionId"]) } ?? "deny"

        func replySelected(_ optionID: String) {
            try? acp.client.respond(id: wireID, result: ["outcome": ["outcome": "selected", "optionId": optionID]])
        }

        // 1. Auto-approve ymux's own per-session Streamable HTTP MCP server (<1 ms, zero popups).
        if toolName == "call_mcp_tool", string(args["ServerName"]) == acp.mcpServerName {
            replySelected(allowOptionID)
            return
        }

        // 2. Enforce read-only sessions strictly at the ACP permission gate.
        if state.sessions.first(where: { $0.id == id })?.readOnly == true {
            if Self.agyReadOnlyAllowedTools.contains(toolName) {
                replySelected(allowOptionID)
            } else {
                replySelected(denyOptionID)
                appendAgyFeedItem(acp, AgentFeedItem(kind: .status, text: "Blocked \(toolName) in read-only mode.", title: "Read-only guard"))
                scheduleAgyFeedFlush(id, acp: acp)
            }
            return
        }

        // 3. Auto-approve if any session-scoped or persistent ymux approval rule matches.
        let activeRules = (agySessionRules[id] ?? []) + (state.settings.agyApprovalRules ?? [])
        if activeRules.contains(where: { $0.matches(toolName: toolName, args: args) }) {
            replySelected(allowOptionID)
            return
        }

        // 4. Escalate as a structured provider-agnostic native approval in Needs you / Inbox / Discussion.
        let key = "agy:\(id):\(toolCallID.isEmpty ? UUID().uuidString : toolCallID)"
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
        let (suggestions, chainedWarning) = AgyApprovalRule.suggestions(toolName: toolName, args: args)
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
            "suggestions": suggestions.map { ["id": $0.id, "label": $0.label, "pattern": $0.pattern] as Object },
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
        guard let acp = agyACPSessions[id], let pending = acp.pendingPermissions.removeValue(forKey: request.id) else {
            throw YmuxError.message("This approval request is no longer active.")
        }
        let decision = string(response["decision"]).lowercased()
        let isAllow = ["allow", "allow_once", "allow_session", "allow_forever", "accept", "approve"].contains(decision)
        let rawPattern = string(response["rule"]).trimmingCharacters(in: .whitespacesAndNewlines)

        var addedRule: AgyApprovalRule?
        var addedForever = false
        if decision == "allow_session" {
            let pattern = rawPattern.isEmpty ? (AgyApprovalRule.suggestions(toolName: pending.toolName, args: pending.args).items.first?.pattern ?? "") : rawPattern
            guard AgyApprovalRule.isValid(pattern) else { throw YmuxError.message("Invalid approval rule syntax: \(pattern)") }
            let rule = AgyApprovalRule(pattern: pattern, syncedToSettings: false)
            agySessionRules[id, default: []].append(rule)
            addedRule = rule
        } else if decision == "allow_forever" {
            let pattern = rawPattern.isEmpty ? (AgyApprovalRule.suggestions(toolName: pending.toolName, args: pending.args).items.first?.pattern ?? "") : rawPattern
            addedRule = try addAgyApprovalRule(pattern: pattern)
            addedForever = true
        }

        try acp.client.respond(id: pending.wireID, result: [
            "outcome": ["outcome": "selected", "optionId": isAllow ? pending.allowOptionID : pending.denyOptionID]
        ])
        attention.removeAll { $0.id == request.id }
        if !attention.contains(where: { $0.sessionID == id }) {
            state.supervisorUpdates?.removeAll { $0.sourceID == id && $0.kind == "Needs human input" && $0.delivery == "pending" }
        }

        // If a rule was just saved, immediately auto-approve any other queued approvals it now covers.
        if let addedRule {
            let scopeIDs = addedForever ? Array(agyACPSessions.keys) : [id]
            for sid in scopeIDs {
                guard let sessionACP = agyACPSessions[sid] else { continue }
                let matches = sessionACP.pendingPermissions.values.filter {
                    addedRule.matches(toolName: $0.toolName, args: $0.args)
                }
                for matched in matches {
                    sessionACP.pendingPermissions.removeValue(forKey: matched.id)
                    try? sessionACP.client.respond(id: matched.wireID, result: [
                        "outcome": ["outcome": "selected", "optionId": matched.allowOptionID]
                    ])
                    attention.removeAll { $0.id == matched.id }
                    if !attention.contains(where: { $0.sessionID == sid }) {
                        state.supervisorUpdates?.removeAll { $0.sourceID == sid && $0.kind == "Needs human input" && $0.delivery == "pending" }
                    }
                }
            }
        }

        acp.activeStatus = acp.pendingPermissions.isEmpty
            ? (acp.runningTools.values.first ?? (acp.activePromptIDs.isEmpty ? nil : "Working…"))
            : "Waiting for approval…"
        flushAgyFeed(id, acp: acp)
        saveUI()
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

    private func scheduleAgyFeedFlush(_ id: String, acp: AgyACPSession) {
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

    private static func stripAgyInjectedContext(_ raw: String) -> String {
        var text = raw
        if text.hasPrefix("The user submitted through ymux:\n") {
            text = String(text.dropFirst("The user submitted through ymux:\n".count))
        }
        if let range = text.range(of: "\n\n<ymux-application-context>") {
            text = String(text[..<range.lowerBound])
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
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

    private static func prettyJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8), !str.isEmpty else { return nil }
        return str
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
