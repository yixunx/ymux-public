import Foundation

/// A trigger (design note 027): a source of lines a check can wait on. ymux compares
/// the lines with `LineWatch` and wakes the lead when they change, as it does for a pull
/// request (#257) or a repository's issues (#279), which are the two built-in triggers.
/// A script trigger is a single read-only script an agent proposes; it runs only once the
/// user has approved that exact version (`TriggerVersion.version`, a hash of its manifest
/// and script). The script prints the current facts, one per line in a stable order, and
/// exits 0; ymux does everything else.
public enum TriggerValue: Codable, Equatable, Hashable, Sendable {
    case string(String), integer(Int), boolean(Bool), strings([String])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .boolean(value) }
        else if let value = try? container.decode(Int.self) { self = .integer(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else { self = .strings(try container.decode([String].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .boolean(let value): try container.encode(value)
        case .strings(let value): try container.encode(value)
        }
    }
    /// The value as JSON (`JSONSerialization`).
    public var json: Any {
        switch self {
        case .string(let value): return value
        case .integer(let value): return value
        case .boolean(let value): return value
        case .strings(let value): return value
        }
    }
    /// Short text for the UI and wake-ups.
    public var text: String {
        switch self {
        case .string(let value): return value
        case .integer(let value): return String(value)
        case .boolean(let value): return value ? "true" : "false"
        case .strings(let value): return "[" + value.joined(separator: ", ") + "]"
        }
    }
    var stringValue: String? { if case .string(let value) = self { return value }; return nil }
    var strings: [String]? { if case .strings(let value) = self { return value }; return nil }
    var bool: Bool? { if case .boolean(let value) = self { return value }; return nil }
}

/// A trigger's arguments, by parameter name.
public typealias TriggerArgs = [String: TriggerValue]

extension Dictionary where Key == String, Value == TriggerValue {
    /// Sorted-key JSON: what a script reads on stdin and in `YMUX_ARGS`, and what poll keys hash.
    public var canonicalJSON: String {
        let object = mapValues(\.json)
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
    /// `name=value` pairs for the UI, in name order.
    public var summary: String { keys.sorted().map { "\($0)=\(self[$0]!.text)" }.joined(separator: " · ") }
}

/// One declared parameter of a trigger.
public struct TriggerParam: Codable, Equatable, Sendable {
    public static let types = ["string", "integer", "boolean", "enum", "string_list"]
    public static let defaultMaxLength = 500
    public static let listLimit = 20

    public var name: String
    public var type: String
    public var required: Bool
    public var defaultValue: TriggerValue?
    public var description: String
    /// string and string_list: a regular expression the whole value must match.
    public var pattern: String?
    /// string and string_list: the longest value (default 500).
    public var maxLength: Int?
    /// enum: the allowed values.
    public var values: [String]?
    /// integer: the range.
    public var min: Int?
    public var max: Int?

    enum CodingKeys: String, CodingKey { case name, type, required, defaultValue = "default", description, pattern, maxLength = "max_length", values, min, max }

    public init(name: String, type: String, required: Bool = false, defaultValue: TriggerValue? = nil, description: String = "", pattern: String? = nil, maxLength: Int? = nil, values: [String]? = nil, min: Int? = nil, max: Int? = nil) {
        self.name = name; self.type = type; self.required = required; self.defaultValue = defaultValue; self.description = description
        self.pattern = pattern; self.maxLength = maxLength; self.values = values; self.min = min; self.max = max
    }

    /// How the schema reads for a person or an agent: `package (string, required, ^[a-z]+$)`.
    public var summary: String {
        var parts = [type]
        if required { parts.append("required") }
        if let values { parts.append(values.joined(separator: "|")) }
        if let pattern { parts.append(pattern) }
        if let min { parts.append("min \(min)") }
        if let max { parts.append("max \(max)") }
        if let defaultValue { parts.append("default \(defaultValue.text)") }
        return "\(name) (\(parts.joined(separator: ", ")))"
    }

    var info: Object {
        var info: Object = ["name": name, "type": type, "required": required, "description": description]
        if let defaultValue { info["default"] = defaultValue.json }
        if let pattern { info["pattern"] = pattern }
        if let maxLength { info["max_length"] = maxLength }
        if let values { info["values"] = values }
        if let min { info["min"] = min }
        if let max { info["max"] = max }
        return info
    }

    /// Checks one value against the parameter.
    func validate(_ value: TriggerValue) throws -> TriggerValue {
        func matches(_ text: String) throws {
            guard text.count <= (maxLength ?? Self.defaultMaxLength) else { throw YmuxError.message("\(name) is longer than \(maxLength ?? Self.defaultMaxLength) characters") }
            guard !text.contains(where: { $0.isNewline }) else { throw YmuxError.message("\(name) can't contain line breaks") }
            if let pattern, text.range(of: "^(?:" + pattern + ")$", options: .regularExpression) == nil {
                throw YmuxError.message("\(name) must match \(pattern)")
            }
        }
        switch (type, value) {
        case ("string", .string(let text)): try matches(text); return value
        case ("enum", .string(let text)):
            guard values?.contains(text) == true else { throw YmuxError.message("\(name) must be one of " + (values ?? []).joined(separator: ", ")) }
            return value
        case ("integer", .integer(let number)):
            if let min, number < min { throw YmuxError.message("\(name) must be at least \(min)") }
            if let max, number > max { throw YmuxError.message("\(name) must be at most \(max)") }
            return value
        case ("boolean", .boolean): return value
        case ("string_list", .strings(let list)):
            guard list.count <= Self.listLimit else { throw YmuxError.message("\(name) takes at most \(Self.listLimit) items") }
            for item in list { try matches(item) }
            return value
        default: break
        }
        throw typeError
    }
    var typeError: YmuxError {
        .message("\(name) must be " + ["string": "a string", "enum": "one of " + (values ?? []).joined(separator: ", "), "integer": "a whole number", "boolean": "true or false", "string_list": "a list of strings"][type, default: type])
    }

    /// Converts a JSON value (`JSONSerialization`) to this parameter's type, then checks it.
    /// The declared type decides how a value is read, since Foundation bridges JSON true and 1 alike.
    func value(json: Any) throws -> TriggerValue {
        let typed: TriggerValue?
        switch type {
        case "string", "enum": typed = (json as? String).map(TriggerValue.string)
        case "integer": typed = (json as? Int).map(TriggerValue.integer)
        case "boolean": typed = (json as? Bool).map(TriggerValue.boolean)
        default: typed = (json as? [String]).map(TriggerValue.strings) ?? ((json as? [Any])?.isEmpty == true ? .strings([]) : nil)
        }
        guard let typed else { throw typeError }
        return try validate(typed)
    }

    /// Reads a parameter declaration from a proposal.
    static func parse(_ value: Any) throws -> TriggerParam {
        guard let object = value as? Object else { throw YmuxError.message("Each param must be an object with name and type") }
        let unknown = Set(object.keys).subtracting(["name", "type", "required", "default", "description", "pattern", "max_length", "values", "min", "max"])
        guard unknown.isEmpty else { throw YmuxError.message("A param doesn't take " + unknown.sorted().joined(separator: ", ")) }
        let name = string(object["name"])
        guard name.range(of: "^[a-z][a-z0-9_]{0,39}$", options: .regularExpression) != nil else { throw YmuxError.message("A param name must be lowercase letters, digits and _, starting with a letter (up to 40)") }
        let type = string(object["type"])
        guard types.contains(type) else { throw YmuxError.message("Param \(name): type must be one of " + types.joined(separator: ", ")) }
        var param = TriggerParam(name: name, type: type, required: object["required"] as? Bool ?? false, description: string(object["description"]))
        guard param.description.count <= 500 else { throw YmuxError.message("Param \(name): description is limited to 500 characters") }
        if let pattern = object["pattern"] {
            guard ["string", "string_list"].contains(type), let text = pattern as? String, !text.isEmpty, text.count <= 300,
                  (try? NSRegularExpression(pattern: text)) != nil else { throw YmuxError.message("Param \(name): pattern must be a valid regular expression (string types only)") }
            param.pattern = text
        }
        if let length = object["max_length"] {
            guard ["string", "string_list"].contains(type), let number = length as? Int, (1...2000).contains(number) else { throw YmuxError.message("Param \(name): max_length must be 1–2000 (string types only)") }
            param.maxLength = number
        }
        if let values = object["values"] {
            guard type == "enum", let list = values as? [String], !list.isEmpty, list.count <= 50, Set(list).count == list.count,
                  list.allSatisfy({ !$0.isEmpty && $0.count <= 100 && !$0.contains(where: \.isNewline) }) else { throw YmuxError.message("Param \(name): values must be 1–50 distinct strings (enum only)") }
            param.values = list
        }
        guard type != "enum" || param.values != nil else { throw YmuxError.message("Param \(name): an enum needs values") }
        for key in ["min", "max"] where object[key] != nil {
            guard type == "integer", let number = object[key] as? Int else { throw YmuxError.message("Param \(name): \(key) must be a whole number (integer only)") }
            if key == "min" { param.min = number } else { param.max = number }
        }
        if let min = param.min, let max = param.max, min > max { throw YmuxError.message("Param \(name): min is above max") }
        if let value = object["default"] {
            guard !param.required else { throw YmuxError.message("Param \(name): a required param has no default") }
            do { param.defaultValue = try param.value(json: value) } catch { throw YmuxError.message("Param \(name) default: " + error.localizedDescription) }
        }
        return param
    }
}

/// What a trigger is, apart from its script: the part of a version the user approves along with the script.
public struct TriggerManifest: Codable, Equatable, Sendable {
    public static let wakeModes = ["settled", "immediate"]
    public static let intervalRange = 60...86400
    public static let defaultInterval = 300
    public static let timeoutRange = 1...300
    public static let defaultTimeout = 60

    public var id: String
    public var title: String
    public var description: String
    public var params: [TriggerParam]
    /// Host variable names only. Omitting an empty list preserves pre-env versions' hashes.
    public var env: [String]?
    /// The default interval of a wait.
    public var everySeconds: Int
    /// The shortest interval a wait may ask for (at least 60).
    public var minEverySeconds: Int
    /// settled: wake once lines have stayed the same for 3 minutes (or differed for 15), like a
    /// pull request; immediate: wake at the first poll that sees a change, like issues.
    public var wake: String
    /// Whether lines that only disappear wake the lead (false: like an issue that closes).
    public var removalsWake: Bool
    public var timeoutSeconds: Int

    enum CodingKeys: String, CodingKey { case id, title, description, params, env, everySeconds = "every_seconds", minEverySeconds = "min_every_seconds", wake, removalsWake = "removals_wake", timeoutSeconds = "timeout_seconds" }

    public init(id: String, title: String, description: String, params: [TriggerParam], everySeconds: Int = defaultInterval, minEverySeconds: Int = 60,
                wake: String = "immediate", removalsWake: Bool = true, timeoutSeconds: Int = defaultTimeout) {
        self.id = id; self.title = title; self.description = description; self.params = params; self.everySeconds = everySeconds
        self.minEverySeconds = minEverySeconds; self.wake = wake; self.removalsWake = removalsWake; self.timeoutSeconds = timeoutSeconds
    }

    public var intervals: ClosedRange<Int> { max(Self.intervalRange.lowerBound, minEverySeconds)...Self.intervalRange.upperBound }

    /// Checks arguments against the declared params: unknown names are refused, defaults filled in.
    public func validate(_ args: TriggerArgs) throws -> TriggerArgs {
        let known = Set(params.map(\.name))
        let unknown = Set(args.keys).subtracting(known)
        guard unknown.isEmpty else { throw YmuxError.message("Trigger \(id) doesn't take " + unknown.sorted().joined(separator: ", ") + (params.isEmpty ? "; it has no params" : "; its params are " + params.map(\.name).joined(separator: ", "))) }
        var result: TriggerArgs = [:]
        for param in params {
            if let value = args[param.name] { result[param.name] = try param.validate(value) }
            else if let value = param.defaultValue { result[param.name] = value }
            else if param.required { throw YmuxError.message("Trigger \(id) needs \(param.name)") }
        }
        return result
    }

    /// Reads and checks arguments from a tool call's JSON object.
    public func validate(json value: Any?) throws -> TriggerArgs {
        guard let value else { return try validate([:]) }
        guard let object = value as? Object else { throw YmuxError.message("trigger args must be an object") }
        let unknown = Set(object.keys).subtracting(params.map(\.name))
        guard unknown.isEmpty else { return try validate(object.mapValues { _ in TriggerValue.string("") }) } // throws: names the unknown params
        var args: TriggerArgs = [:]
        for param in params { if let json = object[param.name] { args[param.name] = try param.value(json: json) } }
        return try validate(args)
    }

    var info: Object {
        ["id": id, "title": title, "description": description, "params": params.map(\.info), "env": env ?? [], "every_seconds": everySeconds, "min_every_seconds": minEverySeconds,
         "wake": wake, "removals_wake": removalsWake, "timeout_seconds": timeoutSeconds]
    }
}

/// One version of a trigger, with its approval record. Kept forever (`Store` table `triggers`),
/// so a wake-up can always be traced to the code that produced it.
public struct TriggerVersion: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable { case pending, approved, rejected, revoked, superseded }
    public static let scriptLimit = 64 * 1024
    /// Trigger IDs under these prefixes are ymux's own (built-in).
    public static let reservedPrefixes = ["github.", "ymux.", "builtin."]
    public static let builtinVersion = "builtin"
    public static let pendingPerGoal = 5

    public var manifest: TriggerManifest
    public var script: String
    /// sha256 of the canonical manifest and the script, lowercase hex.
    public var version: String
    public var status: Status
    public var proposedAt: Date
    public var proposedBySession: String?
    public var proposedByGoal: String?
    public var decidedAt: Date?
    /// Why the user rejected or revoked it, or why ymux set it aside.
    public var reason: String?
    /// The exact human action ymux added to the proposing goal, removed on a decision.
    public var humanAction: String?
    /// Hidden from lists and new waits (the user's Delete); the record stays.
    public var deleted: Bool?

    public var id: String { manifest.id + "@" + version }
    public var triggerID: String { manifest.id }
    public var shortVersion: String { String(version.prefix(8)) }
    public var isBuiltin: Bool { version == Self.builtinVersion }
    /// The interpreter line: `#!/bin/zsh`.
    public var shebang: String { script.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "" }

    public static func hash(_ manifest: TriggerManifest, script: String) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = ((try? encoder.encode(manifest)) ?? Data()) + Data("\n".utf8) + Data(script.utf8)
        return PortableSHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The link a human action carries; it opens this version's card on the Mac and the iPhone.
    public var link: String { Self.link(id: triggerID, version: version) }
    public static func link(id: String, version: String) -> String {
        var components = URLComponents(); components.scheme = "ymux"; components.host = "trigger"
        components.queryItems = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "version", value: version)]
        return components.url?.absoluteString ?? "ymux://trigger?id=\(id)&version=\(version)"
    }
    /// `ymux://trigger?id=…&version=…` → its parts.
    public static func parseLink(_ url: URL) -> (id: String, version: String?)? {
        guard url.scheme == "ymux", url.host == "trigger", let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "id" })?.value, !id.isEmpty else { return nil }
        return (id, items.first(where: { $0.name == "version" })?.value)
    }
}

/// The two triggers ymux runs itself (#257, #279), listed with script triggers.
public enum BuiltinTriggers {
    public static let pullRequestID = "github.pr"
    public static let issuesID = "github.issues"
    public static let ids = [pullRequestID, issuesID]

    public static let pullRequest = TriggerVersion(
        manifest: TriggerManifest(
            id: pullRequestID, title: "GitHub pull request",
            description: "A pull request's state, reviews, comments, resolved threads, pushes and (with wake_on ci) CI, as IDs, logins and URLs. Your own gh login's pushes and comments are ignored. The same as pr_watch.",
            params: [TriggerParam(name: "url", type: "string", required: true, description: "https://HOST/OWNER/REPO/pull/NUMBER"),
                     TriggerParam(name: "wake_on", type: "string_list", description: "Any of " + PullRequestWatch.kinds.joined(separator: ", ") + ". Default: all but ci"),
                     TriggerParam(name: "ignore_authors", type: "string_list", description: "Logins or shell-style patterns, e.g. svc-*"),
                     TriggerParam(name: "ignore_checks", type: "string_list", description: PullRequestWatch.ignoreChecksDescription),
                     TriggerParam(name: "ignore_bots", type: "boolean", defaultValue: .boolean(false))],
            everySeconds: PullRequestWatch.defaultInterval, wake: "settled", removalsWake: true, timeoutSeconds: Int(GitHubCLI.timeout)),
        script: "", version: TriggerVersion.builtinVersion, status: .approved, proposedAt: Date(timeIntervalSinceReferenceDate: 0))

    public static let issues = TriggerVersion(
        manifest: TriggerManifest(
            id: issuesID, title: "GitHub issues",
            description: "A repository's open issues by trusted authors, and with comments their comments, as numbers, IDs and logins. Closed issues don't wake. The same as issue_watch.",
            params: [TriggerParam(name: "repo", type: "string", required: true, description: "https://HOST/OWNER/REPO, or OWNER/REPO on github.com"),
                     TriggerParam(name: "authors", type: "string_list", description: "Trusted GitHub logins. Default: your gh login, which is the user's"),
                     TriggerParam(name: "labels", type: "string_list", description: "Only issues with any of these labels"),
                     TriggerParam(name: "comments", type: "boolean", defaultValue: .boolean(true))],
            everySeconds: IssueWatch.defaultInterval, wake: "immediate", removalsWake: false, timeoutSeconds: Int(GitHubCLI.timeout)),
        script: "", version: TriggerVersion.builtinVersion, status: .approved, proposedAt: Date(timeIntervalSinceReferenceDate: 0))

    public static let all = [pullRequest, issues]
}
