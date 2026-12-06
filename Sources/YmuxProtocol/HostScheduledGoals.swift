import Foundation

/// Scheduled goals (#225) for a client (feature `scheduledGoals`, #266): the list the Mac's
/// Scheduled goals page shows, and its Run Now. A host lists `scheduledGoals` in `hello`;
/// an older one answers these methods with `unknown_method`.
extension HostAPI {
    /// One scheduled goal as the Mac's page shows it. The host formats the schedule and the
    /// model as the Mac does, in the Mac's time zone, so a client shows them as given.
    public struct ScheduledGoal: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        /// May contain `{{timestamp}}`, which each run replaces with its time.
        public var title: String
        public var detail: String
        public var projectIDs: [String]
        /// The primary project's name; nil lets the new goal's lead choose.
        public var projectName: String?
        /// "gpt-6 · high", or "Default model (…)" when the schedule uses the app's default.
        public var modelLabel: String
        /// once, daily, weekly or interval (`GoalRepeat.Kind`).
        public var kind: String
        /// "Every Monday and Friday at 09:00", as the Mac's page says it.
        public var summary: String
        public var enabled: Bool
        public var nextRun: Date?
        public var lastRun: Date?
        /// The goal the last run created; it may have been deleted since.
        public var lastGoalID: String?
        /// Why the last scheduled run couldn't create its goal.
        public var lastError: String?
        public var runCount: Int
        public var revision: Int
        /// Feature `goal.background` (#279): each run's goal runs in the background.
        public var background: Bool? = nil

        public init(id: String, title: String, detail: String, projectIDs: [String], projectName: String? = nil, modelLabel: String, kind: String, summary: String, enabled: Bool, nextRun: Date? = nil, lastRun: Date? = nil, lastGoalID: String? = nil, lastError: String? = nil, runCount: Int, revision: Int, background: Bool? = nil) {
            self.background = background
            self.id = id; self.title = title; self.detail = detail; self.projectIDs = projectIDs; self.projectName = projectName; self.modelLabel = modelLabel
            self.kind = kind; self.summary = summary; self.enabled = enabled; self.nextRun = nextRun; self.lastRun = lastRun
            self.lastGoalID = lastGoalID; self.lastError = lastError; self.runCount = runCount; self.revision = revision
        }

        /// The page's "next …" text: the next run, or why there's none.
        public func nextText(format: (Date) -> String) -> String {
            if let nextRun { return "next " + format(nextRun) }
            return enabled ? "no next run" : kind == "once" && lastRun != nil ? "done" : "paused"
        }
    }
    /// `scheduledGoals.list`: every scheduled goal, in the Mac page's order.
    public struct ScheduledGoals: Codable, Sendable, Equatable {
        public var scheduledGoals: [ScheduledGoal]
        public init(scheduledGoals: [ScheduledGoal]) { self.scheduledGoals = scheduledGoals }
    }
    /// `scheduledGoal.runNow`: the Mac's Run Now. The new goal's ID is the `requestID`, so a
    /// repeated request finds it and answers `duplicate`.
    public struct ScheduledGoalRun: Codable, Sendable, Equatable {
        public var scheduleID: String; public var requestID: String
        public init(scheduleID: String, requestID: String) { self.scheduleID = scheduleID; self.requestID = requestID }
    }
}
