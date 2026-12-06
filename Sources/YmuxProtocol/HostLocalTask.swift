import Foundation

/// Local tasks (feature `goal.localTasks`, protocol 2, #313; docs/local-tasks.md): a lead on a
/// remote host asks the Mac to do one step with a local agent. The request lives on the remote
/// goal (`WorkspaceGoal.localTasks`); the Mac drives every call, since it holds the connection,
/// and each method is idempotent by `taskID`.
extension HostAPI {
    /// One request, as the remote host stores it on the goal and sends it to the Mac.
    /// Its text (`title`, `brief`, `why`) is written by a remote agent: untrusted on the Mac.
    public struct LocalTask: Codable, Sendable, Equatable, Identifiable {
        public enum State: String, Codable, Sendable {
            /// Waiting for the user to approve it on the Mac.
            case pending
            /// A Mac took it: a local goal works on it (`localGoalID`).
            case claimed
            /// The result reached the lead.
            case done
            /// The user declined it; `result` is the reason.
            case declined
            /// Cancelled: the user on the Mac, the lead withdrew it, or the remote goal closed; `result` is why.
            case cancelled
            public var isOpen: Bool { self == .pending || self == .claimed }
        }
        public var id: String
        public var goalID: String
        /// The lead that asked, and its title when it asked.
        public var sessionID: String
        public var requester: String
        public var title: String
        public var brief: String
        public var why: String
        /// A project name the lead suggests for the Mac's local goal.
        public var project: String?
        /// A model the lead suggests; the Mac uses it only if it offers it.
        public var model: ModelRef?
        public var state: State
        public var createdAt: Date
        public var updatedAt: Date
        /// The Mac that claimed it (its host ID and name) and the local goal it became.
        public var claimedBy: String?
        public var claimedByName: String?
        public var localGoalID: String?
        public var claimedAt: Date?
        /// Who finished it: `agent` (a local goal) or `user` (I'll do it myself); for a lead withdrawal, `lead`; for other declines or cancels, empty.
        public var by: String?
        /// The result sent back, or the decline or cancel reason.
        public var result: String?
        /// The local goal's completion evidence.
        public var evidence: String?
        public var finishedAt: Date?
        public init(id: String, goalID: String, sessionID: String, requester: String, title: String, brief: String, why: String, project: String? = nil, model: ModelRef? = nil,
                    state: State = .pending, createdAt: Date = Date(), updatedAt: Date = Date()) {
            self.id = id; self.goalID = goalID; self.sessionID = sessionID; self.requester = requester; self.title = title; self.brief = brief; self.why = why
            self.project = project; self.model = model; self.state = state; self.createdAt = createdAt; self.updatedAt = updatedAt
        }
        /// Limits a request's text is checked against, on both sides.
        public static let titleLimit = 200, briefLimit = 5000, whyLimit = 1500, resultLimit = 32000, evidenceLimit = 16000, reasonLimit = 4000
        /// How long finished requests stay listed (`localTask.list`) and kept on the Mac.
        public static let keptAfterFinishing: TimeInterval = 14 * 86400
    }

    /// `localTask.list`.
    public struct LocalTasks: Codable, Sendable, Equatable {
        public var tasks: [LocalTask]
        public init(tasks: [LocalTask]) { self.tasks = tasks }
    }
    /// Who calls: the Mac's host ID and name, as the remote host records them.
    public struct LocalTaskClaim: Codable, Sendable, Equatable {
        public var taskID: String; public var hostID: String; public var hostName: String
        /// The local goal's ID, chosen before the claim so a repeat names the same one.
        public var localGoalID: String
        public init(taskID: String, hostID: String, hostName: String, localGoalID: String) { self.taskID = taskID; self.hostID = hostID; self.hostName = hostName; self.localGoalID = localGoalID }
    }
    public struct LocalTaskCompletion: Codable, Sendable, Equatable {
        public var taskID: String; public var hostID: String; public var hostName: String
        /// `agent` (the claimed local goal's result) or `user` (I'll do it myself, from pending or claimed).
        public var by: String
        public var result: String
        public var evidence: String?
        public var localGoalID: String?
        public init(taskID: String, hostID: String, hostName: String, by: String, result: String, evidence: String? = nil, localGoalID: String? = nil) {
            self.taskID = taskID; self.hostID = hostID; self.hostName = hostName; self.by = by; self.result = result; self.evidence = evidence; self.localGoalID = localGoalID
        }
    }
    /// `localTask.decline` and `localTask.cancel`.
    public struct LocalTaskRefusal: Codable, Sendable, Equatable {
        public var taskID: String; public var hostID: String; public var hostName: String; public var reason: String
        public init(taskID: String, hostID: String, hostName: String, reason: String) { self.taskID = taskID; self.hostID = hostID; self.hostName = hostName; self.reason = reason }
    }
    /// What a `localTask.*` command did: claimed, completed, declined or cancelled; `duplicate` when
    /// an earlier call already did it; `closed` when the request had already ended otherwise (nothing changed).
    public struct LocalTaskResult: Codable, Sendable, Equatable {
        public var outcome: String
        public var task: LocalTask
        public init(outcome: String, task: LocalTask) { self.outcome = outcome; self.task = task }
    }
}
