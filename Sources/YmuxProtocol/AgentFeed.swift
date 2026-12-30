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

/// Structured timeline item for protocol-driven native agent panels (such as Antigravity ACP).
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
        public init(sessionID: String) { self.sessionID = sessionID }
    }

    /// Snapshot or pushed update of a session's native structured timeline.
    struct SessionFeedSnapshot: Codable, Equatable, Sendable {
        public var sessionID: String
        public var revision: Int
        public var items: [AgentFeedItem]
        public var steps: [AgentFeedStep]?
        public var activeStatus: String?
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
