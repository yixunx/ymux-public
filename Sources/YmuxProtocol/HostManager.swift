import Foundation

/// The goal manager's discussion over the host API (feature `managerDiscussion`, #280):
/// what the phone's Manager tab shows and does. Versions 1 and 2; only version 1's
/// subscribers get its events.
extension HostAPI {
    /// The goal manager as the Mac's goal manager page shows it.
    public struct ManagerState: Codable, Sendable, Equatable {
        public var sessionID: String
        public var title: String
        /// The first user prompt or a rename, when the host has manager.conversations.
        public var description: String?
        /// "codex" or "claude", and the model's name.
        public var provider: String
        public var model: String?
        /// The session's `AgentPhase` (needsYou, running, waiting, idle, unknown) and its label.
        public var phase: String
        public var phaseTitle: String
        /// It's working on a turn: a message now steers it.
        public var running: Bool
        /// Why Clear can't run now ("The goal manager is working…"); nil when it can.
        public var clearBlocker: String?
        /// How many times its discussion was cleared; a new value means the cached one is gone.
        public var clears: Int
        /// Its discussion's length.
        public var total: Int
        /// Actionable inbox messages (#349); absent on older hosts. No automatic manager turn.
        public var inboxCount: Int?
        public var projectID: String?
        public var unseenAt: Date?
        public var lastEntryID: String?
        public var pendingRequests: [PendingApproval]?
        public init(sessionID: String, title: String, provider: String, model: String? = nil, phase: String, phaseTitle: String, running: Bool, clearBlocker: String? = nil, clears: Int, total: Int, inboxCount: Int? = nil, description: String? = nil, pendingRequests: [PendingApproval]? = nil) {
            self.sessionID = sessionID; self.title = title; self.provider = provider; self.model = model; self.phase = phase; self.phaseTitle = phaseTitle
            self.running = running; self.clearBlocker = clearBlocker; self.clears = clears; self.total = total; self.inboxCount = inboxCount; self.description = description
            self.pendingRequests = pendingRequests
        }
    }
    /// Omitted conversationID always addresses the oldest open conversation.
    public struct ManagerTarget: Codable, Sendable, Equatable {
        public var conversationID: String?
        public init(conversationID: String? = nil) { self.conversationID = conversationID }
    }
    /// The list is in creation order. Its first entry is the default.
    public struct ManagerList: Codable, Sendable, Equatable {
        public var revision: Int
        public var conversations: [ManagerState]
        public init(revision: Int, conversations: [ManagerState]) {
            self.revision = revision; self.conversations = conversations
        }
    }
    public struct QuickChatEdit: Codable, Sendable {
        public enum Action: String, Codable, Sendable { case rename, seen, model }
        public var conversationID: String
        public var action: Action
        public var name: String?
        public var model: ModelRef?
        public init(_ id: String, action: Action, name: String? = nil, model: ModelRef? = nil) {
            conversationID = id; self.action = action; self.name = name; self.model = model
        }
    }
    public struct ManagerMutation: Codable, Sendable, Equatable {
        public var projectID: String?
        public var requestID: String
        public var conversationID: String?
        public init(requestID: String, conversationID: String? = nil) {
            self.requestID = requestID; self.conversationID = conversationID
        }
    }
    /// `manager.get`: nil `manager` when there's no goal manager.
    public struct ManagerResult: Codable, Sendable, Equatable {
        public var revision: Int; public var manager: ManagerState?
        public init(revision: Int, manager: ManagerState?) { self.revision = revision; self.manager = manager }
    }
    /// `manager.discussion`: newest first, paged back with `before` as `goal.discussion` is.
    public struct ManagerDiscussionQuery: Codable, Sendable, Equatable {
        public var conversationID: String?
        public var before: String?; public var limit: Int?
        public init(before: String? = nil, limit: Int? = nil, conversationID: String? = nil) { self.conversationID = conversationID; self.before = before; self.limit = limit }
    }
    public struct ManagerDiscussion: Codable, Sendable, Equatable {
        public var revision: Int
        /// The manager and clear count the entries belong to; empty `sessionID` when there's no manager.
        public var sessionID: String; public var clears: Int
        /// Newest first. Kinds: `reply` (the user), `message` (the manager's answer) and
        /// `update` (its answer to a turn ymux started; `quotedAction` says what started it).
        public var entries: [Entry]
        public var before: String?
        public var total: Int
        public init(revision: Int, sessionID: String, clears: Int, entries: [Entry], before: String? = nil, total: Int) {
            self.revision = revision; self.sessionID = sessionID; self.clears = clears; self.entries = entries; self.before = before; self.total = total
        }
    }
    /// `manager.message`: a new turn when the manager is idle, steering while it works.
    /// The request ID becomes the discussion entry's ID. Outcome `sent` or `steered`.
    /// `attachments` (feature `manager.attachments`, #325): images as on `goal.reply`, stored in
    /// the goal manager's attachment folder and linked under the text; the text may be empty.
    public struct ManagerMessage: Codable, Sendable, Equatable {
        public var quickChat: Bool?
        public var conversationID: String?
        public var text: String; public var requestID: String
        public var attachments: [Attachment]?
        public init(text: String, requestID: String, attachments: [Attachment]? = nil, conversationID: String? = nil) { self.conversationID = conversationID; self.text = text; self.requestID = requestID; self.attachments = attachments }
    }
    /// `manager.attachment` (feature `manager.attachments`): part of a file the goal manager's
    /// discussion links as `assets/…`, as `goal.attachment` reads a goal's. The answer is an
    /// `AttachmentChunk` with an empty `goalID`.
    public struct ManagerAttachmentQuery: Codable, Sendable, Equatable {
        public var conversationID: String?
        public var path: String; public var offset: Int?; public var length: Int?
        public init(path: String, offset: Int? = nil, length: Int? = nil, conversationID: String? = nil) { self.conversationID = conversationID; self.path = path; self.offset = offset; self.length = length }
    }
    /// `manager.clear`: starts the goal manager a new conversation and empties its
    /// discussion, as the Mac's Clear does; the host keeps the old one in Past Sessions (#479). Outcome `cleared`; a repeat is a duplicate.
    public struct ManagerClear: Codable, Sendable, Equatable {
        public var quickChat: Bool?
        public var conversationID: String?
        public var requestID: String
        public init(requestID: String, conversationID: String? = nil) { self.conversationID = conversationID; self.requestID = requestID }
    }

    /// `manager.changed`: the goal manager's state, whole (nil when there's none).
    public struct ManagerChanged: Codable, Sendable, Equatable {
        public var conversationID: String?
        public var revision: Int; public var manager: ManagerState?
        public init(revision: Int, manager: ManagerState?) { self.conversationID = manager?.sessionID; self.revision = revision; self.manager = manager }
    }
    /// `manager.discussion.appended`: new entries, oldest first. When `sessionID` or
    /// `clears` isn't what the client cached, a `manager.discussion.cleared` came first.
    public struct ManagerDiscussionAppended: Codable, Sendable, Equatable {
        public var conversationID: String?
        public var revision: Int; public var sessionID: String; public var clears: Int; public var entries: [Entry]
        public init(revision: Int, sessionID: String, clears: Int, entries: [Entry]) { self.conversationID = sessionID; self.revision = revision; self.sessionID = sessionID; self.clears = clears; self.entries = entries }
    }
    /// `manager.discussion.cleared`: the discussion started over (a clear, or another goal manager).
    public struct ManagerDiscussionCleared: Codable, Sendable, Equatable {
        public var conversationID: String?
        public var revision: Int; public var sessionID: String; public var clears: Int
        public init(revision: Int, sessionID: String, clears: Int) { self.conversationID = sessionID; self.revision = revision; self.sessionID = sessionID; self.clears = clears }
    }
}
