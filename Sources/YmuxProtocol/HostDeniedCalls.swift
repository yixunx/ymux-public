import Foundation

/// Allowing a call that an agent's permission system denied, from a Mac's window (feature
/// `goal.deniedCalls`, protocol 2, #477; docs/architecture.md, "Allowing a denied call").
extension HostAPI {
    /// A denied call as its session carries it. The client makes the request's text from `call`
    /// with the same code as the host, so a new wording needs a new feature name.
    public struct DeniedCall: Codable, Sendable, Equatable {
        public var id: String
        public var threadID: String
        /// The call as the agent's CLI reported it.
        public var call: String
        public var deniedAt: Date
        public var allowedAt: Date?
        public var deniedAgain: Bool?
        public init(id: String, threadID: String, call: String, deniedAt: Date, allowedAt: Date?, deniedAgain: Bool?) {
            self.id = id; self.threadID = threadID; self.call = call; self.deniedAt = deniedAt; self.allowedAt = allowedAt; self.deniedAgain = deniedAgain
        }
    }
    /// The denied call that one of a goal's requests is about, and how sending the user's permission went.
    public struct DeniedCallLink: Codable, Sendable, Equatable {
        public var id: String
        /// waiting, sending, failed or unconfirmed; nil until the user allows it.
        public var delivery: String?
        public var problem: String?
        /// How many times the user has allowed it.
        public var attempts: Int?
        public init(id: String, delivery: String? = nil, problem: String? = nil, attempts: Int? = nil) { self.id = id; self.delivery = delivery; self.problem = problem; self.attempts = attempts }
    }
    /// `goal.allowDeniedCall`: the user pressed Allow on the request about this call.
    public struct DeniedCallPermission: Codable, Sendable, Equatable {
        public var goalID: String
        /// `DeniedCallLink.id`.
        public var callID: String
        /// The link's `attempts` when the user pressed the button. The host takes each number once,
        /// so a repeated or late request sends nothing.
        public var attempt: Int
        /// Allow Similar Too.
        public var similar: Bool
        /// The text the window showed, which goes to the agent as the user's message.
        public var text: String
        public init(goalID: String, callID: String, attempt: Int, similar: Bool, text: String) {
            self.goalID = goalID; self.callID = callID; self.attempt = attempt; self.similar = similar; self.text = text
        }
    }
}

extension HostClient {
    /// Never queued: the user decides about what the window shows now. A lost answer isn't asked for
    /// again either, because the workspace shows what the host did.
    public func allowDeniedCall(_ permission: HostAPI.DeniedCallPermission) async throws -> HostAPI.CommandResult {
        guard supports(.goalDeniedCalls), protocolVersion >= 2 else { throw HostAPI.Failure(.unknownMethod, "Update ymuxd on this host to allow a denied call from here.") }
        return try await call(.goalAllowDeniedCall, permission)
    }
}
