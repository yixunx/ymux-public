import Foundation

extension HostAPI {
    /// Protocol 2 only. The provider binding and private session fields stay on the host.
    public struct ChatHistoryRequest: Sendable, Codable {
        public enum Operation: String, Sendable, Codable { case list, search, read, attachment, restore, delete, problem, importEarlier }
        public var operation: Operation
        public var ids: [String]
        public var query: String?
        public var attachment: ManagerAttachmentQuery?
        public init(_ operation: Operation, ids: [String] = [], query: String? = nil) {
            self.operation = operation; self.ids = ids; self.query = query
        }
    }

    public struct ChatHistory: Sendable, Codable {
        public struct Item: Sendable, Codable {
            public var id: String, sessionID: String, provider: String, title: String, projectID: String, projectName: String
            public var startedAt: Date, lastUsedAt: Date
            public var messages: Int, bytes: Int
            public var model: ModelRef?
            public var fromTranscript: Bool?
            public init(id: String, sessionID: String, provider: String, title: String, projectID: String, projectName: String,
                        startedAt: Date, lastUsedAt: Date, messages: Int, bytes: Int, model: ModelRef?, fromTranscript: Bool?) {
                self.id = id; self.sessionID = sessionID; self.provider = provider; self.title = title
                self.projectID = projectID; self.projectName = projectName; self.startedAt = startedAt; self.lastUsedAt = lastUsedAt
                self.messages = messages; self.bytes = bytes; self.model = model; self.fromTranscript = fromTranscript
            }
        }
        public struct Match: Sendable, Codable {
            public var id: String, entryID: String?
            public var before: String?, text: String?, after: String?
            public init(id: String, entryID: String?, before: String?, text: String?, after: String?) {
                self.id = id; self.entryID = entryID; self.before = before; self.text = text; self.after = after
            }
        }
        public var items: [Item]?
        public var entries: [Entry]?
        public var attachment: AttachmentChunk?
        public var matches: [Match]?
        public var problem: String?
        public init() {}
    }
}

extension HostClient {
    public func quickChatHistory(_ request: HostAPI.ChatHistoryRequest) async throws -> HostAPI.ChatHistory {
        try await call(.quickChatHistory, request, timeout: 120)
    }

    public func quickChatDiscussion(_ id: String, before: String? = nil) async throws -> HostAPI.ManagerDiscussion {
        try await call(.quickChatDiscussion, HostAPI.ManagerDiscussionQuery(before: before, limit: 50, conversationID: id))
    }
}
