import Foundation

/// The permission mode a Claude conversation was in when its last turn ended, kept only while
/// nothing can have changed it since (#390). `--resume` alone can come back wider: a session in
/// Manual (`default`) starts in the settings' `defaultMode`, which may be bypassPermissions.
struct ClaudePermissionMode: Codable, Equatable {
    var threadID: String
    var mode: String

    /// The modes ymux passes with `--permission-mode`, as Claude Code 2.1.332 names them: only
    /// those that can come back wider without it (`plan` does where ExitPlanMode is denied).
    /// `acceptEdits`, `auto` and `dontAsk` come back by themselves, and a saved one could be
    /// wider than the session by now if something other than its terminal changed it.
    /// `bypassPermissions` comes back only where a new session would start in it. A name ymux
    /// doesn't know isn't passed either.
    static let restorable: Set<String> = ["default", "plan"]
}

/// Something a Claude conversation scheduled for itself: a CronCreate job, or the next wakeup
/// of a self-paced `/loop` (ScheduleWakeup).
struct ClaudeSchedule: Codable, Equatable {
    var id: String
    var recurring = false
    var prompt = ""
    /// When Claude Code said it runs next, in milliseconds since 1970.
    var nextFireAt: Double?
    var isWakeup: Bool { id == Self.wakeupID }
    static let wakeupID = "wakeup"
    init(id: String, recurring: Bool = false, prompt: String = "", nextFireAt: Double? = nil) {
        self.id = id; self.recurring = recurring; self.prompt = prompt; self.nextFireAt = nextFireAt
    }
    init?(_ object: Object) {
        guard let id = object["id"] as? String, !id.isEmpty else { return nil }
        self.init(id: id, recurring: object["recurring"] as? Bool ?? true, prompt: String((object["prompt"] as? String ?? "").prefix(200)), nextFireAt: (object["nextFireAt"] as? NSNumber)?.doubleValue)
    }
    var object: Object {
        var value: Object = ["id": id, "recurring": recurring, "prompt": prompt]
        if let nextFireAt { value["nextFireAt"] = nextFireAt }
        return value
    }
}

/// What a Claude conversation's plugin knew at the end of its last turn, kept for its next
/// process: `--resume` restores an unexpired CronCreate job, so a new process that has
/// scheduled nothing isn't one with nothing scheduled.
struct ClaudeWorkRecord: Codable, Equatable {
    var threadID: String
    /// The conversation's last message then; another one now means something ran unfollowed.
    var row: String
    var schedules: [ClaudeSchedule]
    /// Why the schedules and background tasks may not be all there is; empty when they are.
    var unknown: [String]
}

/// The permission mode Claude Code last wrote into a conversation's history (#390, source 1,
/// approved by the owner): a `permission-mode` row, or the mode on a prompt's row. Read only to
/// keep a resume from being wider than before the stop.
///
/// Measured on 2.1.332: a change during a turn (EnterPlanMode, an approval's "allow all edits",
/// Shift-Tab) isn't written until the next prompt or a SIGHUP exit, and a SIGKILL loses it. So
/// before a stop the row can be behind: `changing` says the last turn called a tool that changes
/// the mode, and keys are the keyboard lock's. After a SIGHUP exit the last row is the mode the
/// process ended in.
enum ClaudeModeHistory {
    struct Reading: Equatable {
        var mode: String
        /// A tool after the last row may have changed the mode.
        var changing: Bool
    }
    static let changingTools: Set<String> = ["EnterPlanMode", "ExitPlanMode"]
    /// Reads the history from its end; nil when it can't be read or isn't understood.
    static func last(in history: URL, thread: String) -> Reading? {
        guard let handle = try? FileHandle(forReadingFrom: history) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        for window in [UInt64(1 << 20), UInt64(16 << 20)] {
            let start = size > window ? size - window : 0
            guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
            var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
            if start > 0, !lines.isEmpty { lines.removeFirst() }
            var reading: Reading?
            for line in lines {
                let row = Data(line)
                // Only rows that can matter are decoded.
                guard row.range(of: Data("ermission".utf8)) != nil || row.range(of: Data("PlanMode".utf8)) != nil else { continue }
                guard let entry = (try? JSONSerialization.jsonObject(with: row)) as? Object else { return nil }
                if entry["isSidechain"] as? Bool == true { continue }
                let type = string(entry["type"])
                if type == "permission-mode" || (type == "user" && entry["permissionMode"] != nil) {
                    guard string(entry["sessionId"]) == thread, let mode = entry["permissionMode"] as? String, !mode.isEmpty else { return nil }
                    reading = Reading(mode: mode, changing: false)
                } else if type == "assistant", reading != nil {
                    let names = (object(entry["message"])["content"] as? [Object] ?? []).filter { string($0["type"]) == "tool_use" }.map { string($0["name"]) }
                    if names.contains(where: changingTools.contains) { reading?.changing = true }
                }
            }
            if let reading { return reading }
            if start == 0 { return nil }
        }
        return nil
    }
}

/// Whether a Claude session has work of its own that ends with its process.
enum ClaudeSessionWork: Equatable {
    case none
    case some([String])
    /// Not known to have none, which counts as having some.
    case unknown([String])
    /// The plugin's reason for a conversation whose earlier turns it didn't follow: Claude Code's
    /// own list of schedules (CronList) settles it.
    static let unfollowed = "earlier turns weren’t followed"
    var summary: String {
        switch self {
        case .none: "none"
        case .some(let items): items.joined(separator: "; ")
        case .unknown(let reasons): "unknown: " + reasons.joined(separator: "; ")
        }
    }
}

/// The plugin's answer to `quiesce`: what Claude Code is doing at that moment. Anything the
/// plugin couldn't find out is nil.
struct ClaudeQuiesce: Equatable {
    /// No turn runs, starts or is being recorded, and no prompt is being submitted.
    var idle: Bool
    var draft: String?
    var queued: Int?
    var compacting: Bool
    var surfaces: [String]?
    var runningTools: Int
    var tasks: [String]
    var schedules: [ClaudeSchedule]
    var unknown: [String]
    var permissionMode: String?
    init?(_ object: Object) {
        guard let idle = object["idle"] as? Bool, let compacting = object["compacting"] as? Bool, let runningTools = object["runningTools"] as? Int,
              let tasks = object["tasks"] as? [String], let schedules = object["schedules"] as? [Object], let unknown = object["unknown"] as? [String] else { return nil }
        let parsed = schedules.compactMap(ClaudeSchedule.init)
        guard parsed.count == schedules.count else { return nil }
        self.idle = idle; self.compacting = compacting; self.runningTools = runningTools; self.tasks = tasks; self.schedules = parsed; self.unknown = unknown
        draft = object["draft"] as? String; queued = object["queued"] as? Int
        surfaces = object["surfaces"] as? [String]; permissionMode = object["permissionMode"] as? String
    }
}

@MainActor extension Coordinator {
    // MARK: Permission mode

    /// The mode this session's conversation is in, as far as ymux knows it. The one place it's
    /// taken from: another source would be compared here, and sources that disagree are `differs`.
    func knownClaudePermissionMode(_ session: Session) -> KnownPermissionMode {
        guard session.provider == .claude, session.activeTurn == nil, let saved = session.claudePermissionMode, saved.threadID == session.threadID else { return .unknown }
        return .known(saved.mode)
    }
    /// The mode to resume this session's conversation in, or nil to leave it to Claude Code.
    /// `history` is the last mode its conversation's history has, read as it's started, once its
    /// earlier process has ended (source 1, approved by the owner only so that a resume is no more
    /// permissive than before the stop). It's used only if no key reached the terminal since the
    /// last prompt, which Claude Code writes with the mode; a key may have changed it since, and an
    /// earlier process that didn't end on SIGHUP (SIGKILL, a crash) didn't write that change. With
    /// `Stop`'s saved mode the two must agree, or neither is passed.
    func claudePermissionModeToRestore(_ session: Session, history: ClaudeModeHistory.Reading? = nil) -> String? {
        let saved: String? = { if case .known(let mode) = knownClaudePermissionMode(session) { return mode }; return nil }()
        let graceful = session.isHibernated || claudeGracefulRestarting.contains(session.id)
        let written = session.claudeQuietSincePrompt == true || graceful ? history : nil
        guard case .known(let mode) = KnownPermissionMode.combine(stop: saved, history: written) else { return nil }
        // `auto` only when waking a hibernated agent or completing a SIGHUP graceful refresh, whose
        // mode was confirmed as it stopped: passed, it comes back as `auto` or, with auto turned off,
        // `default`; left out, in the settings' mode.
        guard ClaudePermissionMode.restorable.contains(mode) || (mode == "auto" && graceful) else { return nil }
        return mode
    }
    /// The plugin saw the session's mode `age` milliseconds ago. Input since then may have
    /// changed it (Shift-Tab), and Claude Code reports a mode only at the end of a turn.
    func noteClaudePermissionMode(_ index: Int, mode: String, age: Double) {
        guard state.sessions[index].activeTurn == nil else { return }
        let session = state.sessions[index], seen = Date().addingTimeInterval(-max(0, age) / 1000)
        var value: ClaudePermissionMode? = ClaudePermissionMode(threadID: session.threadID, mode: mode)
        if let key = terminalKeys[session.id], key >= seen { value = nil }
        if session.claudePermissionMode != value { state.sessions[index].claudePermissionMode = value; saveUI() }
    }
    /// The person pressed a key, pasted or clicked in this agent's terminal.
    public func noteTerminalInput(_ id: String, _ kind: TerminalInputKind) {
        guard kind != .report else { return }
        terminalInputs[id] = Date()
        guard kind == .key else { return }
        terminalKeys[id] = Date()
        if let i = state.sessions.firstIndex(where: { $0.id == id }), state.sessions[i].claudePermissionMode != nil || state.sessions[i].claudeQuietSincePrompt != nil {
            state.sessions[i].claudePermissionMode = nil; state.sessions[i].claudeQuietSincePrompt = nil; saveUI()
        }
    }

    // MARK: Background work and schedules

    func claudeSessionWork(_ id: String, now: Date = Date()) -> ClaudeSessionWork {
        guard let session = state.sessions.first(where: { $0.id == id }), session.provider == .claude else { return .unknown(["not a Claude session"]) }
        guard claudeReady.contains(id), now.timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10 else { return .unknown(["not connected"]) }
        guard let report = claudeWorkReports[id], report.threadID == session.threadID else { return .unknown(["no report from its plugin"]) }
        let items = (claudeBackgroundTasks[id] ?? []) + report.schedules.map { ($0.isWakeup ? "scheduled wakeup: " : "scheduled prompt: ") + SessionPreview.text($0.prompt) }
        if !items.isEmpty { return .some(items) }
        return report.unknown.isEmpty ? .none : .unknown(report.unknown)
    }
    /// The plugin's list of what the conversation scheduled, with its background tasks.
    func noteClaudeWork(_ index: Int, _ body: Object) {
        guard let schedules = body["schedules"] as? [Object], let unknown = body["unknown"] as? [String] else { return }
        let session = state.sessions[index], known = claudeWorkReports[session.id]
        let report = ClaudeWorkRecord(threadID: session.threadID, row: known?.threadID == session.threadID ? known?.row ?? "" : "", schedules: schedules.compactMap(ClaudeSchedule.init), unknown: unknown)
        claudeWorkReports[session.id] = report
        // Between turns (a job deleted in its dialog, say) the conversation ends where it did.
        if session.activeTurn == nil, !report.row.isEmpty, session.claudeWork != report { state.sessions[index].claudeWork = report; saveUI() }
    }
    /// The heartbeat of a settled session says where its conversation ends now, which makes the
    /// lists so far the conversation's, and the permission mode of its last turn.
    func noteSettledClaudeWork(_ index: Int, _ body: Object) {
        let session = state.sessions[index]
        guard string(body["threadId"]) == session.threadID else { return }
        if let row = body["row"] as? String, var report = claudeWorkReports[session.id], report.threadID == session.threadID {
            report.row = row; claudeWorkReports[session.id] = report
            if session.claudeWork != report { state.sessions[index].claudeWork = report; saveUI() }
        }
        if let mode = body["permissionMode"] as? String, string(body["permissionModeThread"]) == session.threadID {
            noteClaudePermissionMode(index, mode: mode, age: (body["permissionModeAge"] as? NSNumber)?.doubleValue ?? 0)
        }
    }
    /// What a new process of this conversation starts from. Nil: nothing is known about it.
    func claudeWorkForNewProcess(_ session: Session) -> Object? {
        guard let work = session.claudeWork, work.threadID == session.threadID, !work.row.isEmpty else { return nil }
        // A wakeup isn't restored by --resume (Claude Code 2.1.332), nor is a job that came due while it was away.
        let now = Date().timeIntervalSince1970 * 1000
        let schedules = work.schedules.filter { !$0.isWakeup && ($0.recurring || ($0.nextFireAt ?? .infinity) > now) }
        // Background tasks, MCP servers and shells ended with the process that ran them.
        let unknown = work.unknown.filter { !$0.hasPrefix("mcp:") && $0 != "shell" }
        return ["row": work.row, "schedules": schedules.map(\.object), "unknown": unknown]
    }

    // MARK: Quiesce

    /// Asks the plugin what Claude Code is doing, and to refuse ymux's prompts for `milliseconds`
    /// (at most 10 s) if it's idle.
    func claudeQuiesce(_ id: String, milliseconds: Int) async throws -> ClaudeQuiesce {
        // Never starts one: an agent that isn't connected isn't asked.
        guard claudeReady.contains(id), Date().timeIntervalSince(claudeHeartbeats[id] ?? .distantPast) < 10, claudePluginFeatures[id]?.contains("quiesce") == true else { throw YmuxError.message("This agent's plugin can't be asked to hold still") }
        guard let answer = ClaudeQuiesce(try await claudeCommand(id, operation: "quiesce", fields: ["milliseconds": milliseconds], timeout: 15)) else { throw YmuxError.message("The plugin's answer isn't usable") }
        return answer
    }
    func releaseClaudeQuiesce(_ id: String) async throws {
        guard claudeReady.contains(id) else { return }
        _ = try await claudeCommand(id, operation: "release", timeout: 15)
    }
}

/// What input to a terminal is, for a Claude session that waits for its next prompt.
public enum TerminalInputKind: Sendable {
    /// The emulator's own: answers to the program's queries, focus and pointer movement.
    case report
    /// The person's text, a paste or a click: none of these changes the permission mode
    /// (probed on Claude Code 2.1.332: clicks over the prompt's footer don't).
    case text
    /// Anything else, such as Shift-Tab, or Return, which can run `/plan`.
    case key

    /// A terminal's raw input. Several in one message count as the last case among them.
    static func of(_ data: Data) -> TerminalInputKind {
        guard let text = String(data: data, encoding: .utf8) else { return .key }
        var rest = Substring(text), kind = TerminalInputKind.report
        while let first = rest.unicodeScalars.first {
            guard first == "\u{1B}" else {
                guard first.value >= 0x20, first.value != 0x7F else { return .key }
                kind = .text; rest = Substring(rest.unicodeScalars.dropFirst()); continue
            }
            let sequence = rest.dropFirst()
            if sequence.hasPrefix("[200~") {
                guard let end = sequence.range(of: "\u{1B}[201~") else { return .key }
                kind = .text; rest = sequence[end.upperBound...]
            } else if sequence.hasPrefix("[") {
                guard let end = sequence.dropFirst().unicodeScalars.firstIndex(where: { (0x40...0x7E).contains($0.value) }) else { return .key }
                guard let step = control(String(sequence[sequence.index(after: sequence.startIndex)..<end]), sequence.unicodeScalars[end]) else { return .key }
                if step == .text { kind = .text }
                rest = sequence[sequence.unicodeScalars.index(after: end)...]
            } else if sequence.hasPrefix("]") || sequence.hasPrefix("P") {
                // An OSC or DCS answer, up to BEL or ST.
                guard let end = sequence.unicodeScalars.firstIndex(where: { $0.value == 0x07 || $0 == "\u{1B}" }) else { return .key }
                var next = sequence.unicodeScalars.index(after: end)
                if sequence.unicodeScalars[end] == "\u{1B}" {
                    guard next < sequence.endIndex, sequence.unicodeScalars[next] == "\\" else { return .key }
                    next = sequence.unicodeScalars.index(after: next)
                }
                rest = sequence[next...]
            } else { return .key }
        }
        return kind
    }
    private static func control(_ parameters: String, _ final: Unicode.Scalar) -> TerminalInputKind? {
        switch final {
        case "I", "O": return parameters.isEmpty ? .report : nil
        case "c": return parameters.hasPrefix("?") || parameters.hasPrefix(">") ? .report : nil
        case "R", "n": return .report
        case "u", "y": return parameters.hasPrefix("?") ? .report : nil
        // SGR mouse: 35, with any of Shift, Option and Control, is movement without a button.
        case "M", "m":
            guard parameters.hasPrefix("<") else { return nil }
            return (Int(parameters.dropFirst().prefix { $0 != ";" }) ?? 0) & ~28 == 35 ? .report : .text
        default: return nil
        }
    }
}
