import Foundation

/// One step in an agent's live progress checklist (e.g. Antigravity `update_steps` or ACP `plan`).
public struct AgentFeedStep: Codable, Identifiable, Equatable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        case pending
        case inProgress = "in_progress"
        case done
        case skipped
        case failed
    }

    public var id: String
    public var title: String
    public var status: Status

    public init(id: String = UUID().uuidString, title: String, status: Status) {
        self.id = id
        self.title = title
        self.status = status
    }
}

/// A structured item in the Chat UI timeline.
/// Foundation-only so macOS, Linux (`ymuxd`), and iOS share the exact same model.
public struct AgentFeedItem: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case user, thought, assistant, tool, background, compaction, status
    }
    public enum ToolStatus: String, Codable, Sendable {
        case pending, inProgress, completed, failed, cancelled
    }

    public var id: String
    public var kind: Kind
    public var text: String
    public var title: String?
    public var subtitle: String?
    public var toolKind: String?
    public var toolStatus: ToolStatus?
    public var diffOld: String?
    public var diffNew: String?
    public var diffPath: String?
    public var output: String?
    /// Normalized absolute file path on the owning host when the tool wrote full output to disk.
    public var outputFile: String?
    /// True when `output` is a truncated preview (either saved to `outputFile` or clipped at the feed limit).
    public var outputTruncated: Bool?
    /// Full inline character count before feed clipping (set when clipped without an existing `outputFile`).
    public var outputTotalChars: Int?
    /// Byte size of `outputFile` on the owning host, when safely known.
    public var outputFileBytes: Int?
    /// Formatted tool call arguments recorded when the tool was invoked (bounded for snapshot safety).
    public var arguments: String?
    public var timestamp: Date
    /// Whether `timestamp` reflects when the event actually occurred (`false` for timestamp-less history replays).
    /// `nil` on payloads from older builds is treated as known for backward compatibility.
    public var timestampKnown: Bool?

    /// Wall-clock completion, independent of execution duration (which can exclude approval waits).
    public var completedAt: Date?
    public var durationMs: Int?
    public var exitCode: Int?
    public var contextDelta: Int?
    public var contextDeltaTools: Int?
    public var argumentBytes: Int?
    public var outputBytes: Int?
    public var readOffset: Int?
    public var readLimit: Int?
    public var bypassRequested: Bool?
    public var decision: FeedDecision?
    public var receipt: TurnReceipt?
    public var cacheDrop: CacheDrop?
    public var compactionReason: String?
    public var hasSummary: Bool?

    public var hasKnownTimestamp: Bool { timestampKnown ?? true }

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        text: String = "",
        title: String? = nil,
        subtitle: String? = nil,
        toolKind: String? = nil,
        toolStatus: ToolStatus? = nil,
        diffOld: String? = nil,
        diffNew: String? = nil,
        diffPath: String? = nil,
        output: String? = nil,
        outputFile: String? = nil,
        outputTruncated: Bool? = nil,
        outputTotalChars: Int? = nil,
        outputFileBytes: Int? = nil,
        arguments: String? = nil,
        timestamp: Date = Date(),
        timestampKnown: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.title = title
        self.subtitle = subtitle
        self.toolKind = toolKind
        self.toolStatus = toolStatus
        self.diffOld = diffOld
        self.diffNew = diffNew
        self.diffPath = diffPath
        self.output = output
        self.outputFile = outputFile
        self.outputTruncated = outputTruncated
        self.outputTotalChars = outputTotalChars
        self.outputFileBytes = outputFileBytes
        self.arguments = arguments
        self.timestamp = timestamp
        self.timestampKnown = timestampKnown
    }
}

public extension HostAPI {
    /// Request for a session's native structured timeline (`session.feed`).
    struct SessionFeedRequest: Codable, Equatable, Sendable {
        public var sessionID: String
        /// The client takes `session.feed.changed` for this agent from now on, instead of the whole feed at every change
        /// (feature `session.panel`).
        public var changes: Bool?
        public var reload: Bool?
        public init(sessionID: String, changes: Bool? = nil, reload: Bool? = nil) {
            self.sessionID = sessionID; self.changes = changes; self.reload = reload
        }
    }

    /// `session.timeline` (feature `session.timeline`): the end of a goal's agent's conversation, for the phone. With what
    /// it already has, it gets what changed, and with `wait` the answer comes once there is something new, or after 25 s.
    struct SessionTimelineRequest: Codable, Equatable, Sendable {
        public var goalID: String
        public var sessionID: String
        public var stream: String?
        public var after: Int?
        public var wait: Bool?
        public init(goalID: String, sessionID: String, stream: String? = nil, after: Int? = nil, wait: Bool? = nil) {
            self.goalID = goalID; self.sessionID = sessionID; self.stream = stream; self.after = after; self.wait = wait
        }
    }

    /// Snapshot or pushed update of a session's native structured timeline.
    struct SessionFeedSnapshot: Codable, Equatable, Sendable {
        public var sessionID: String
        public var revision: Int
        public var items: [AgentFeedItem]
        public var steps: [AgentFeedStep]?
        public var activeStatus: String?
        public var meter: ContextMeter?
        /// Set when `items` has only what's new or different since this revision: a client that has it puts them in with
        /// `items(changing:)`, any other asks for the feed again.
        public var base: Int?
        /// The oldest item that's still there; a client drops those before it.
        public var first: String?
        /// Names the sequence `revision` counts in; it's another one after the feed or the host started over.
        public var stream: String?
        /// How many older items there are that `session.timeline` leaves out.
        public var earlier: Int?
        public init(sessionID: String, revision: Int, items: [AgentFeedItem], steps: [AgentFeedStep]? = nil, activeStatus: String? = nil) {
            self.sessionID = sessionID
            self.revision = revision
            self.items = items
            self.steps = steps
            self.activeStatus = activeStatus
        }
    }

    /// Request to interrupt an agent's active turn (`session.interrupt`).
    struct SessionInterruptRequest: Codable, Equatable, Sendable {
        public var sessionID: String
        public var requestID: String
        public init(sessionID: String, requestID: String) {
            self.sessionID = sessionID
            self.requestID = requestID
        }
    }

    /// `session.setPanel` uses `panel` true for Chat UI and false for Terminal.
    struct SessionPanel: Codable, Equatable, Sendable {
        public var sessionID: String
        public var panel: Bool
        public var requestID: String
        public init(sessionID: String, panel: Bool, requestID: String) { self.sessionID = sessionID; self.panel = panel; self.requestID = requestID }
    }

    /// Provider-agnostic native approval request surfaced on goals (v1 iPhone & v2 Mac).
    struct PendingApproval: Codable, Equatable, Sendable, Identifiable {
        public struct Option: Codable, Equatable, Sendable, Identifiable {
            public var id: String
            public var label: String
            public var style: String
            /// What choosing it saves, such as the rule behind "Always allow".
            public var note: String?
            public init(id: String, label: String, style: String = "secondary", note: String? = nil) {
                self.id = id
                self.label = label
                self.style = style
                self.note = note
            }
        }
        /// A file the agent wants to change; `diff` has a `+`, `-` or space before each line, and a long one is cut.
        public struct Change: Codable, Equatable, Sendable {
            public var path: String
            /// "add", "delete", "replace" (a file's whole contents) or "update".
            public var kind: String
            public var diff: String
            public init(path: String, kind: String, diff: String) { self.path = path; self.kind = kind; self.diff = diff }
        }
        public struct Question: Codable, Equatable, Sendable, Identifiable {
            public struct Choice: Codable, Equatable, Sendable {
                public var label: String
                public var detail: String?
                public var preview: String?
                public init(label: String, detail: String? = nil, preview: String? = nil) {
                    self.label = label; self.detail = detail; self.preview = preview
                }
            }
            public var id: String
            public var text: String
            public var choices: [Choice]
            public var multiple: Bool
            /// The answer is a secret, typed unseen.
            public var secret: Bool
            /// Only one of `choices` can be the answer; nil from a host that doesn't say.
            public var onlyChoices: Bool?
            /// What the answer field says while it's empty, and what it starts with.
            public var placeholder: String?
            public var prefill: String?
            public init(id: String, text: String, choices: [Choice], multiple: Bool, secret: Bool) {
                self.id = id; self.text = text; self.choices = choices; self.multiple = multiple; self.secret = secret
            }
        }
        public struct RuleSuggestion: Codable, Equatable, Sendable, Identifiable {
            public var id: String
            public var label: String
            public var pattern: String
            public var patterns: [String]?
            public init(id: String, label: String, pattern: String, patterns: [String]? = nil) {
                self.id = id
                self.label = label
                self.pattern = pattern
                self.patterns = patterns
            }
        }

        public var id: String
        public var sessionID: String
        public var agentName: String
        public var method: String
        public var title: String
        public var detail: String
        public var command: String?
        public var path: String?
        public var bypassSandbox: Bool?
        public var reason: String?
        public var supportsRuleBuilder: Bool?
        public var suggestions: [RuleSuggestion]?
        public var chainedWarning: String?
        public var options: [Option]
        /// "execute", "edit", "read", "network", "mcp", "plan" or "question", for the card's icon.
        public var kind: String? = nil
        /// Where the command runs, when that isn't the agent's own folder.
        public var folder: String? = nil
        public var target: String? = nil
        public var changes: [Change]? = nil
        /// Answered with `{"answers": {<question ID>: {"answers": [...]}}}` instead of an option.
        public var questions: [Question]? = nil
        /// Only the agent's terminal takes the answer; a client shows what's asked.
        public var inTerminal: Bool? = nil
        /// Whether an iPhone app from before `pendingRequests` shows all of it: that one always says "Allow once"
        /// and "Deny", and shows the command, the path or the detail, whichever comes first. It was made for Antigravity's.
        public var isPlain: Bool {
            method == "agy/requestPermission" || questions == nil && inTerminal == nil && changes == nil && folder == nil && options.first?.label == "Allow once"
                && [command ?? "", path ?? "", detail].filter { !$0.isEmpty }.count <= 1
        }

        public init(
            id: String,
            sessionID: String,
            agentName: String,
            method: String,
            title: String,
            detail: String,
            command: String? = nil,
            path: String? = nil,
            bypassSandbox: Bool? = nil,
            reason: String? = nil,
            supportsRuleBuilder: Bool? = nil,
            suggestions: [RuleSuggestion]? = nil,
            chainedWarning: String? = nil,
            options: [Option] = []
        ) {
            self.id = id
            self.sessionID = sessionID
            self.agentName = agentName
            self.method = method
            self.title = title
            self.detail = detail
            self.command = command
            self.path = path
            self.bypassSandbox = bypassSandbox
            self.reason = reason
            self.supportsRuleBuilder = supportsRuleBuilder
            self.suggestions = suggestions
            self.chainedWarning = chainedWarning
            self.options = options
        }
    }
}

/// Shared syntax for Antigravity rule editors and the host's matcher.
public enum AgyRuleSyntax {
    public static func isValid(_ pattern: String) -> Bool { parse(pattern) != nil }

    public static func parse(_ raw: String) -> (action: String, target: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.firstIndex(of: "("), trimmed.hasSuffix(")") else { return nil }
        let action = String(trimmed[..<open]).trimmingCharacters(in: .whitespaces)
        let target = String(trimmed[trimmed.index(after: open)..<trimmed.index(before: trimmed.endIndex)])
        guard !action.isEmpty, !target.isEmpty else { return nil }
        return (action, target)
    }
}

public extension HostAPI.SessionFeedSnapshot {
    /// The items after this change of `old`; nil when they don't fit together.
    func items(changing old: [AgentFeedItem]) -> [AgentFeedItem]? {
        guard base != nil else { return items }
        guard let first else { return items.isEmpty ? old : nil }
        guard let start = old.firstIndex(where: { $0.id == first }) else { return items.first?.id == first ? items : nil }
        var next = Array(old[start...])
        var places = Dictionary(next.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        for item in items {
            if let at = places[item.id] { next[at] = item } else { places[item.id] = next.count; next.append(item) }
        }
        return next
    }
}
