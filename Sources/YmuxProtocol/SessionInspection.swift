import Foundation

/// Compact, independent of timeline revisions. The owning host explains the measurement.
public struct ContextMeter: Codable, Equatable, Sendable {
    public var used: Int?
    public var ceiling: Int?
    public var compactAt: Int?
    public var basis: String
    public var estimated: Bool?
    public var threadID: String?
    public var callID: String?
    public init(used: Int? = nil, ceiling: Int? = nil, basis: String) {
        self.used = used
        self.ceiling = ceiling
        self.basis = basis
    }
}

public struct FeedDecision: Codable, Equatable, Sendable {
    public var decision: String
    public var source: String?
    public var reason: String?
    public var risk: String?
    public init(_ decision: String, source: String? = nil, reason: String? = nil, risk: String? = nil) {
        self.decision = decision
        self.source = source
        self.reason = reason.map { String($0.prefix(500)) }
        self.risk = risk
    }
}

public struct TurnReceipt: Codable, Equatable, Sendable {
    public var turnID: String
    public var calls: Int
    public var output: Int
    public var durationMs: Int?
    public var uncached: Int?
    public var cost: Double?
    public var costReported: Bool?
    public init(turnID: String, calls: Int = 0, output: Int = 0) {
        self.turnID = turnID
        self.calls = calls
        self.output = output
    }
}

public struct CacheDrop: Codable, Equatable, Sendable {
    public var turnID: String
    public var uncached: Int
    public var observation: String?
    public var creationTokens: Int?
    public init(turnID: String, uncached: Int, observation: String?, creationTokens: Int?) {
        self.turnID = turnID
        self.uncached = uncached
        self.observation = observation
        self.creationTokens = creationTokens
    }
    public var label: String {
        "Cache drop · ~\(InspectionCall.tokens(uncached)) uncached" + (observation.map { " (\($0))" } ?? "")
    }
    public var explanation: String {
        "Estimated from the adjacent call’s cache_read shortfall against the previous prompt."
            + (creationTokens.map { " Explicit cache write (cache_creation_input_tokens): \($0)." } ?? "")
    }
}

/// Details resolved from the current timeline only when inspection is requested.
public struct InspectionCallTool: Codable, Equatable, Sendable {
    public var id: String?
    public var name: String?
    public var title: String?
    public var subtitle: String?
    public var outputBytes: Int?
    public var argumentBytes: Int?
    public var canJump: Bool?

    public init(id: String?, name: String?, title: String? = nil, subtitle: String? = nil,
                outputBytes: Int? = nil, argumentBytes: Int? = nil, canJump: Bool? = nil) {
        self.id = id
        self.name = name
        self.title = title
        self.subtitle = subtitle
        self.outputBytes = outputBytes
        self.argumentBytes = argumentBytes
        self.canJump = canJump
    }
}

public struct InspectionCall: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var turnID: String
    /// Full prompt including cache reads and writes.
    public var prompt: Int
    public var cacheRead: Int?
    public var cacheWrite: Int?
    public var output: Int
    public var reasoning: Int?
    public var total: Int?
    public var stop: String?
    public var ttftMs: Int?
    public var turnDurationMs: Int?
    public var cost: Double?
    public var costReported: Bool?
    public var model: String?
    public var ceiling: Int?
    public var drop: CacheDrop?
    public var tools: [String]?
    public var toolID: String?
    /// In the same order as tools. toolID remains the last result for older clients.
    public var toolIDs: [String]?
    public var turnNumber: Int?
    public var callInTurn: Int?
    public var toolEntries: [InspectionCallTool]?
    public var delta: Int?
    public init(id: String, turnID: String, prompt: Int, output: Int) {
        self.id = id
        self.turnID = turnID
        self.prompt = prompt
        self.output = output
    }
    public static func tokens(_ value: Int) -> String {
        guard value >= 1000 else { return String(value) }
        return String(format: "%.1fk", Double(value) / 1000).replacingOccurrences(of: ".0k", with: "k")
    }
    public static func duration(_ ms: Int) -> String {
        let seconds = ms / 1000
        if seconds >= 60 { return String(format: "%dm %02ds", seconds / 60, seconds % 60) }
        return ms < 1000 ? "\(ms)ms" : "\(seconds)s"
    }
}

public struct InspectionFact: Codable, Equatable, Sendable {
    public var name: String
    public var value: Int
    public init(_ name: String, _ value: Int) { self.name = name; self.value = value }
}

public struct InspectionSection: Codable, Equatable, Sendable {
    public var tab: String
    public var shape: String
    public var title: String
    public var precision: String
    public var meter: ContextMeter?
    public var facts: [InspectionFact]?
    public var calls: [InspectionCall]?
    public var earlier: Int?
    public var document: String?
    public var source: String?
    public var itemID: String?
    public init(_ tab: String, _ shape: String, _ title: String, _ precision: String,
                meter: ContextMeter? = nil, facts: [InspectionFact]? = nil, calls: [InspectionCall]? = nil,
                earlier: Int? = nil, document: String? = nil, source: String? = nil, itemID: String? = nil) {
        self.tab = tab
        self.shape = shape
        self.title = title
        self.precision = precision
        self.meter = meter
        self.facts = facts
        self.calls = calls
        self.earlier = earlier
        self.document = document
        self.source = source
        self.itemID = itemID
    }
}

public struct SessionInspection: Codable, Equatable, Sendable {
    public var sections: [InspectionSection]
    public init(sections: [InspectionSection]) { self.sections = sections }
}

public struct SessionInspectRequest: Codable, Sendable {
    public var sessionID: String
    public var threadID: String
    public var tab: String
    public init(sessionID: String, threadID: String, tab: String) {
        self.sessionID = sessionID
        self.threadID = threadID
        self.tab = tab
    }
}
