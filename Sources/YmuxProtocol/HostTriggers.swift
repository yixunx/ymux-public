import Foundation

/// Triggers (feature `triggers`): what a check can wait on, and the user's approval of the
/// script triggers agents propose. The phone's Scheduled screen and a remote Mac's Triggers
/// tab read `trigger.list` and decide with `trigger.decide`, naming the exact version they
/// showed; the host refuses a decision on any other version. There are no events for
/// triggers: a client reads the list again when it shows it, after a decision, and when a
/// goal's human action links a trigger (`ymux://trigger?id=…&version=…`).
extension HostAPI {
    /// A parameter a check passes to the trigger, as the approval card shows it.
    public struct TriggerParam: Codable, Sendable, Equatable {
        public var name: String
        /// string, integer, boolean, enum or string_list.
        public var type: String
        public var required: Bool
        /// The default, as text ("latest", "false", "[a, b]").
        public var defaultText: String?
        public var description: String
        public var pattern: String?
        public var maxLength: Int?
        public var values: [String]?
        public var min: Int?
        public var max: Int?
        public init(name: String, type: String, required: Bool, defaultText: String? = nil, description: String, pattern: String? = nil, maxLength: Int? = nil, values: [String]? = nil, min: Int? = nil, max: Int? = nil) {
            self.name = name; self.type = type; self.required = required; self.defaultText = defaultText; self.description = description
            self.pattern = pattern; self.maxLength = maxLength; self.values = values; self.min = min; self.max = max
        }
        /// "package (string, required, [a-z]+)": the card's one-line summary.
        public var summary: String {
            var parts = [type]
            if required { parts.append("required") }
            if let values { parts.append(values.joined(separator: " | ")) }
            if let pattern { parts.append("matches " + pattern) }
            if let min { parts.append("≥ \(min)") }
            if let max { parts.append("≤ \(max)") }
            if let defaultText { parts.append("default " + defaultText) }
            return name + " (" + parts.joined(separator: ", ") + ")"
        }
    }

    /// One version of a trigger: its manifest and script, and the user's decision on it.
    public struct TriggerVersion: Codable, Sendable, Equatable, Identifiable {
        public var id: String { version }
        /// The full sha256 of the manifest and script; `builtin` for a built-in trigger.
        public var version: String
        /// pending, approved, rejected, revoked, superseded or builtin.
        public var status: String
        public var title: String
        public var description: String
        public var params: [TriggerParam]
        /// Requested host variable names. Values never travel over the host API.
        public var env: [String]?
        public var everySeconds: Int
        public var minEverySeconds: Int
        /// settled or immediate.
        public var wake: String
        public var removalsWake: Bool
        public var timeoutSeconds: Int
        /// The whole script; nil for a built-in trigger.
        public var script: String?
        public var proposedAt: Date?
        public var proposedByGoalID: String?
        public var proposedByGoalTitle: String?
        public var decidedAt: Date?
        /// Why the user rejected or revoked it, or what replaced it.
        public var reason: String?
        public init(version: String, status: String, title: String, description: String, params: [TriggerParam], everySeconds: Int, minEverySeconds: Int, wake: String, removalsWake: Bool, timeoutSeconds: Int,
                    env: [String]? = nil, script: String? = nil, proposedAt: Date? = nil, proposedByGoalID: String? = nil, proposedByGoalTitle: String? = nil, decidedAt: Date? = nil, reason: String? = nil) {
            self.version = version; self.status = status; self.title = title; self.description = description; self.params = params; self.env = env
            self.everySeconds = everySeconds; self.minEverySeconds = minEverySeconds; self.wake = wake; self.removalsWake = removalsWake; self.timeoutSeconds = timeoutSeconds
            self.script = script; self.proposedAt = proposedAt; self.proposedByGoalID = proposedByGoalID; self.proposedByGoalTitle = proposedByGoalTitle
            self.decidedAt = decidedAt; self.reason = reason
        }
        public var shortVersion: String { String(version.prefix(8)) }
        public var isBuiltin: Bool { version == "builtin" }
        /// The script's first line.
        public var shebang: String { script.map { String($0.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") } ?? "" }
        /// "Every 1800 s (min 600) · wake immediate · timeout 60 s".
        public var settingsSummary: String {
            "Every \(everySeconds) s" + (minEverySeconds > 60 ? " (min \(minEverySeconds))" : "") + " · wake \(wake)" + (removalsWake ? "" : ", removals don't wake")
                + (isBuiltin ? "" : " · timeout \(timeoutSeconds) s")
        }
    }

    /// A check waiting on a trigger.
    public struct TriggerWait: Codable, Sendable, Equatable, Identifiable {
        public var id: String { goalID + "/" + checkID }
        public var goalID: String
        public var goalTitle: String
        public var checkID: String
        public var condition: String
        /// The arguments as JSON values, and as the card shows them.
        public var args: [String: JSONValue]
        public var argsSummary: String
        public var everySeconds: Int
        /// The version its baseline came from (short), if one has run for it.
        public var version: String?
        /// approved (it runs), waiting_for_approval, rejected, revoked, args_invalid or unknown_trigger.
        public var approval: String
        /// waiting_for_first_poll, unchanged, changed_settling, changed_update_queued or error,
        /// for a wait that runs; otherwise the approval.
        public var status: String
        public var lastPollAt: Date?
        public var baselineAt: Date?
        public var lastError: String?
        /// When a change was queued, while the lead's delivery is still unconfirmed.
        public var wakeQueuedAt: Date?
        public var running: Bool
        public init(goalID: String, goalTitle: String, checkID: String, condition: String, args: [String: JSONValue], argsSummary: String, everySeconds: Int, version: String? = nil,
                    approval: String, status: String, lastPollAt: Date? = nil, baselineAt: Date? = nil, lastError: String? = nil, running: Bool = false, wakeQueuedAt: Date? = nil) {
            self.goalID = goalID; self.goalTitle = goalTitle; self.checkID = checkID; self.condition = condition; self.args = args; self.argsSummary = argsSummary
            self.everySeconds = everySeconds; self.version = version; self.approval = approval; self.status = status
            self.lastPollAt = lastPollAt; self.baselineAt = baselineAt; self.lastError = lastError; self.running = running
            self.wakeQueuedAt = wakeQueuedAt
        }
    }

    /// One trigger: its versions, oldest first, and the checks waiting on it.
    public struct Trigger: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var builtin: Bool
        public var versions: [TriggerVersion]
        public var waits: [TriggerWait]
        public init(id: String, builtin: Bool, versions: [TriggerVersion], waits: [TriggerWait]) { self.id = id; self.builtin = builtin; self.versions = versions; self.waits = waits }
        public var pending: TriggerVersion? { versions.last { $0.status == "pending" } }
        public var approved: TriggerVersion? { versions.last { $0.status == "approved" || $0.status == "builtin" } }
        /// The version the list shows: the approved one, else the newest.
        public var current: TriggerVersion? { approved ?? versions.last }
        /// The version a pending one would replace, for its diff: the approved one, else the
        /// newest decided one before it.
        public func base(for version: TriggerVersion) -> TriggerVersion? {
            if let approved, approved.version != version.version { return approved }
            guard let i = versions.firstIndex(where: { $0.version == version.version }) else { return nil }
            return versions[..<i].last { $0.script != nil }
        }
        /// Rejected or revoked with nothing approved or pending: the list collapses it.
        public var isClosed: Bool { approved == nil && pending == nil }
    }

    /// `trigger.list`: built-in triggers first, then script triggers by first proposal.
    public struct Triggers: Codable, Sendable, Equatable {
        public var triggers: [Trigger]
        public init(triggers: [Trigger]) { self.triggers = triggers }
        public var pendingCount: Int { triggers.filter { $0.pending != nil }.count }
        public func version(id: String, version: String?) -> (Trigger, TriggerVersion)? {
            guard let trigger = triggers.first(where: { $0.id == id }) else { return nil }
            if let version { return trigger.versions.first { $0.version == version }.map { (trigger, $0) } }
            return (trigger.pending ?? trigger.current).map { (trigger, $0) }
        }
    }

    /// `trigger.decide`: approve, reject, revoke or delete, for exactly `version`.
    public struct TriggerDecision: Codable, Sendable, Equatable {
        public var id: String
        public var version: String
        /// approve, reject, revoke or delete.
        public var decision: String
        public var reason: String?
        public var requestID: String
        /// An older client can decode the version but can't show its requested variables.
        public var understandsEnv: Bool?
        public init(id: String, version: String, decision: String, reason: String? = nil, requestID: String) {
            self.id = id; self.version = version; self.decision = decision; self.reason = reason; self.requestID = requestID
        }
    }

    /// `trigger.runOnce`: runs a pending or approved version once, with a waiting check's
    /// arguments (`goalID` and `checkID`) or the given ones, and shows its lines. No
    /// baseline moves and no lead is woken.
    public struct TriggerRunOnce: Codable, Sendable, Equatable {
        public var id: String
        public var version: String
        public var args: [String: JSONValue]?
        public var goalID: String?
        public var checkID: String?
        public var understandsEnv: Bool?
        public init(id: String, version: String, args: [String: JSONValue]? = nil, goalID: String? = nil, checkID: String? = nil) {
            self.id = id; self.version = version; self.args = args; self.goalID = goalID; self.checkID = checkID
        }
    }
    public struct TriggerRunResult: Codable, Sendable, Equatable {
        public var lines: [String]
        /// Why the run failed (exit status and the end of stderr, a timeout, too much output).
        public var error: String?
        public var seconds: Double
        public init(lines: [String], error: String? = nil, seconds: Double) { self.lines = lines; self.error = error; self.seconds = seconds }
    }

    /// `ymux://trigger?id=…&version=…`, the link a proposal's human action carries.
    /// The requests that link a trigger's card: they change when a proposal asks the user or a
    /// decision answers it, which is when a client reads `trigger.list` again.
    public static func triggerRequests(_ actions: [String]) -> [String] {
        actions.filter { $0.contains("ymux://trigger?") }.sorted()
    }

    public static func triggerLink(_ url: URL) -> (id: String, version: String?)? {
        guard url.scheme == "ymux", url.host == "trigger", let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty else { return nil }
        return (id, items.first { $0.name == "version" }?.value)
    }
}

extension HostAPI.TriggerVersion {
    /// What the user approves, as lines: the settings, the params and the script. The card's
    /// Changes view diffs these against the version it would replace.
    public var reviewLines: [String] {
        var lines = ["title: " + title]
        lines += description.split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { ($0.offset == 0 ? "description: " : "  ") + $0.element }
        lines += ["every_seconds: \(everySeconds)", "min_every_seconds: \(minEverySeconds)", "wake: " + wake, "removals_wake: \(removalsWake)", "timeout_seconds: \(timeoutSeconds)"]
        if let env { lines.append("env: " + env.joined(separator: ", ")) }
        lines += params.map { "param " + $0.summary + ($0.description.isEmpty ? "" : ": " + $0.description) }
        lines.append("script:")
        lines += (script ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return lines
    }
}

extension HostAPI {
    /// A line of a diff with context: kept (" "), removed ("-") or added ("+").
    public struct DiffLine: Sendable, Equatable, Hashable {
        public enum Kind: String, Sendable { case kept = " ", removed = "-", added = "+" }
        public var kind: Kind
        public var text: String
        public init(_ kind: Kind, _ text: String) { self.kind = kind; self.text = text }
    }
    /// Every line of `new`, with the lines of `old` it no longer has, in order.
    public static func diff(from old: [String], to new: [String]) -> [DiffLine] {
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [DiffLine] = [], i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removed.contains(i) { result.append(.init(.removed, old[i])); i += 1 }
            else if j < new.count, inserted.contains(j) { result.append(.init(.added, new[j])); j += 1 }
            else { if j < new.count { result.append(.init(.kept, new[j])) }; i += 1; j += 1 }
        }
        return result
    }
}

extension HostClient {
    /// The host's triggers. Throws `unknownMethod` for a host without `.triggers`.
    public func triggers() async throws -> HostAPI.Triggers {
        guard supports(.triggers) else { throw HostAPI.Failure(.unknownMethod, "Update ymux on your Mac to see triggers here") }
        return try await call(.triggerList, Empty())
    }
    /// The user's decision on exactly `version`. A repeat with the same `requestID` is answered `duplicate`.
    public func decideTrigger(id: String, version: String, decision: String, reason: String? = nil, requestID: String = UUID().uuidString) async throws -> HostAPI.CommandResult {
        guard supports(.triggers) else { throw HostAPI.Failure(.unknownMethod, "Update ymux on your Mac to approve triggers from here") }
        var request = HostAPI.TriggerDecision(id: id, version: version, decision: decision, reason: reason, requestID: requestID)
        if supports(.triggerEnv) { request.understandsEnv = true }
        return try await call(.triggerDecide, request)
    }
    /// Runs a version once; the host waits for the script (at most 300 s).
    public func runTriggerOnce(_ run: HostAPI.TriggerRunOnce) async throws -> HostAPI.TriggerRunResult {
        guard supports(.triggers) else { throw HostAPI.Failure(.unknownMethod, "Update ymux on your Mac to run triggers from here") }
        var request = run
        if supports(.triggerEnv) { request.understandsEnv = true }
        return try await call(.triggerRunOnce, request, timeout: 330)
    }
}
