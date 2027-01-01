import Foundation
import YmuxProtocol

/// When a scheduled goal runs (#225). Times of day are in the Mac's current time zone.
public struct GoalRepeat: Codable, Equatable {
    public enum Kind: String, Codable, CaseIterable, Identifiable {
        case once, daily, weekly, interval
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .once: "Once"
            case .daily: "Every day"
            case .weekly: "Every week"
            case .interval: "At an interval"
            }
        }
    }
    public var kind: Kind
    /// once: when it runs. daily and weekly: the first day it may run, and the
    /// time of day it runs at. interval: the first run.
    public var start: Date
    /// weekly: ISO weekdays, 1 = Monday … 7 = Sunday.
    public var weekdays: [Int]?
    /// interval: minutes between runs.
    public var everyMinutes: Int?
    public static let minimumMinutes = 5
    public static let weekdayNames = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]

    public init(kind: Kind, start: Date, weekdays: [Int]? = nil, everyMinutes: Int? = nil) {
        self.kind = kind; self.start = Self.wholeMinute(start); self.weekdays = weekdays; self.everyMinutes = everyMinutes
    }
    static func wholeMinute(_ date: Date) -> Date { Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60) }

    public func validate() throws {
        guard start.isHostDate else { throw YmuxError.message("Invalid schedule start time") }
        switch kind {
        case .once, .daily: break
        case .weekly:
            guard let days = weekdays, !days.isEmpty, days.allSatisfy((1...7).contains) else { throw YmuxError.message("A weekly schedule needs at least one weekday") }
        case .interval:
            guard let minutes = everyMinutes, minutes >= Self.minimumMinutes, minutes <= 60 * 24 * 366 else {
                throw YmuxError.message("Use an interval of at least \(Self.minimumMinutes) minutes")
            }
        }
    }

    /// The first run strictly after `date`, or nil when there is none (a one-time
    /// schedule whose time has passed).
    public func occurrence(after date: Date, calendar: Calendar = .current) -> Date? {
        switch kind {
        case .once:
            return start > date ? start : nil
        case .interval:
            guard let minutes = everyMinutes, minutes > 0 else { return nil }
            if start > date { return start }
            let step = Double(minutes) * 60
            return start.addingTimeInterval(((date.timeIntervalSince(start) / step).rounded(.down) + 1) * step)
        case .daily, .weekly:
            let time = calendar.dateComponents([.hour, .minute], from: start)
            let days = Set(kind == .weekly ? weekdays ?? [] : Array(1...7))
            guard !days.isEmpty else { return nil }
            var day = calendar.startOfDay(for: max(start, date))
            for _ in 0..<9 {
                if let candidate = calendar.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: 0, of: day),
                   candidate > date, candidate >= start, days.contains(Self.isoWeekday(candidate, calendar)) { return candidate }
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { return nil }
                day = next
            }
            return nil
        }
    }
    public static func isoWeekday(_ date: Date, _ calendar: Calendar) -> Int { (calendar.component(.weekday, from: date) + 5) % 7 + 1 }

    /// "Every Monday and Friday at 09:00", for the page and for agents.
    public func summary(calendar: Calendar = .current) -> String {
        let time = Self.format(start, .clock, calendar)
        switch kind {
        case .once: return "Once, " + Self.format(start, .once, calendar)
        case .daily: return "Every day at \(time)"
        case .weekly:
            let days = (weekdays ?? []).filter((1...7).contains).sorted()
            let names = days == [1, 2, 3, 4, 5] ? "weekday" : days == [6, 7] ? "Saturday and Sunday" :
                ListFormatter.localizedString(byJoining: days.map { calendar.standaloneWeekdaySymbols[$0 % 7] })
            return "Every \(names) at \(time)"
        case .interval:
            let minutes = everyMinutes ?? 0
            let every = minutes % 60 == 0 ? (minutes == 60 ? "hour" : "\(minutes / 60) hours") : "\(minutes) minutes"
            return "Every \(every), from " + Self.format(start, .interval, calendar)
        }
    }
    /// Fixed POSIX formats shared by schedule previews, retry warnings and watch notices.
    /// VerbatimFormatStyle goes straight to ICU, without corelibs' failable CF time zone bridge (#543).
    public enum Format {
        case clock, once, interval, preview, dateTime, timestamp, watch

        var pattern: Date.FormatString {
            let hour = Date.FormatStyle.Symbol.VerbatimHour.twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)
            switch self {
            case .clock: return "\(hour: hour):\(minute: .twoDigits)"
            case .once: return "\(weekday: .abbreviated) \(day: .defaultDigits) \(month: .abbreviated) \(year: .padded(4)) at \(hour: hour):\(minute: .twoDigits)"
            case .interval: return "\(weekday: .abbreviated) \(day: .defaultDigits) \(month: .abbreviated) at \(hour: hour):\(minute: .twoDigits)"
            case .preview: return "\(weekday: .abbreviated) \(day: .defaultDigits) \(month: .abbreviated) \(hour: hour):\(minute: .twoDigits)"
            case .dateTime: return "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: hour):\(minute: .twoDigits)"
            case .timestamp: return "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: hour):\(minute: .twoDigits):\(second: .twoDigits)"
            case .watch: return "\(year: .padded(4))-\(month: .twoDigits)-\(day: .twoDigits) \(hour: hour):\(minute: .twoDigits) \(timeZone: .specificName(.short))"
            }
        }
    }

    public static func format(_ date: Date, _ format: Format, _ calendar: Calendar = .current) -> String {
        guard date.isHostDate else { return "unknown" }
        return Date.VerbatimFormatStyle(format: format.pattern, locale: Locale(identifier: "en_US_POSIX"),
                                        timeZone: calendar.timeZone, calendar: calendar).format(date)
    }

    static func watchTime(_ date: Date) -> String { format(date, .watch) }
}

/// A goal ymux creates on a schedule (#225): each run creates a new goal with
/// this title, description, projects and model, like New goal does.
public struct ScheduledGoal: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    /// May contain `{{timestamp}}`, replaced by the run's time.
    public var title = ""
    public var detail = ""
    /// The primary project first; empty lets the new goal's lead choose.
    public var projectIDs: [String] = []
    /// Nil uses the app's default model when the goal is created.
    public var modelChoice: ModelChoice?
    public var schedule: GoalRepeat
    /// Each run's goal runs in the background (#279), and a run whose previous run's
    /// goal is still open is skipped.
    public var background: Bool?
    public var enabled = true
    public var nextRun: Date?
    public var lastRun: Date?
    public var lastGoalID: String?
    public var lastError: String?
    /// A background schedule's latest skipped run, while its last run's goal is still open,
    /// and how many it skipped for that goal (#295). Cleared when a run starts. The open goal
    /// leaves Background with this as its reason (`backgroundProblems`).
    public var skippedRunAt: Date?
    public var skippedRuns: Int?
    public var runCount: Int?
    public var revision = 0
    public var createdAt = Date()
    public init(schedule: GoalRepeat) { self.schedule = schedule }

    public static let timestampToken = "{{timestamp}}"
    /// Replaces `{{timestamp}}` with the run's local time, `yyyy-MM-dd HH:mm:ss`.
    public static func resolve(_ text: String, at date: Date) -> String {
        text.replacingOccurrences(of: timestampToken, with: GoalRepeat.format(date, .timestamp))
    }
}

@MainActor extension Coordinator {
        public var scheduledGoals: [ScheduledGoal] { view.scheduledGoals }

    /// Adds `schedule`, or replaces the one with its ID when `expectedRevision`
    /// matches; returns it as saved. Run state (last run, count) is kept.
    @discardableResult public func saveScheduledGoal(_ schedule: ScheduledGoal, expectedRevision: Int?, now: Date = Date()) throws -> ScheduledGoal {
        var item = schedule
        item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        item.schedule = GoalRepeat(kind: item.schedule.kind, start: item.schedule.start, weekdays: item.schedule.kind == .weekly ? item.schedule.weekdays.map { Array(Set($0)).sorted() } : nil,
                                   everyMinutes: item.schedule.kind == .interval ? item.schedule.everyMinutes : nil)
        let sample = ScheduledGoal.resolve(item.title, at: now)
        guard !item.title.isEmpty, sample.count <= 200, item.detail.count <= 8000 else {
            throw YmuxError.message("Use a title of 1–200 characters (with {{timestamp}} replaced) and a description up to 8000 characters")
        }
        try item.schedule.validate()
        item.projectIDs = try validatedGoalProjects(item.projectIDs)
        if let choice = item.modelChoice { item.modelChoice = try resolveModel(choice) }
        var list = scheduledGoals
        let index = list.firstIndex { $0.id == item.id }
        if let index {
            guard expectedRevision == list[index].revision else { throw YmuxError.message("This scheduled goal changed; read it again and use its current revision") }
            let old = list[index]
            item.lastRun = old.lastRun; item.lastGoalID = old.lastGoalID; item.runCount = old.runCount; item.createdAt = old.createdAt
            item.lastError = old.lastError; item.skippedRunAt = old.skippedRunAt; item.skippedRuns = old.skippedRuns
            item.revision = old.revision + 1
        } else {
            guard UUID(uuidString: item.id) != nil else { throw YmuxError.message("Unknown scheduled goal") }
            item.revision = 1; item.createdAt = now; item.lastRun = nil; item.lastGoalID = nil; item.runCount = nil; item.lastError = nil
            item.skippedRunAt = nil; item.skippedRuns = nil
        }
        item.nextRun = item.enabled ? item.schedule.occurrence(after: now) : nil
        if item.enabled, item.nextRun == nil { throw YmuxError.message("Choose a time in the future") }
        if let index { list[index] = item } else { list.append(item) }
        let before = state.scheduledGoals
        state.scheduledGoals = list
        do { try persist("scheduled_goal.saved") } catch { state.scheduledGoals = before; throw error }
        return item
    }

    public func deleteScheduledGoal(_ id: String, expectedRevision: Int) throws {
        guard let index = scheduledGoals.firstIndex(where: { $0.id == id }) else { throw YmuxError.message("Unknown scheduled goal") }
        guard scheduledGoals[index].revision == expectedRevision else { throw YmuxError.message("This scheduled goal changed; read it again and use its current revision") }
        let before = state.scheduledGoals
        state.scheduledGoals?.remove(at: index)
        if state.scheduledGoals?.isEmpty == true { state.scheduledGoals = nil }
        do { try persist("scheduled_goal.deleted") } catch { state.scheduledGoals = before; throw error }
    }

    /// Creates a goal for every enabled schedule whose time has come. A schedule
    /// that missed several runs while ymux was closed runs once, then moves to its
    /// next time after now. The goal and the schedule's new state are saved
    /// together, so a crash can't create the same run twice.
    func runDueScheduledGoals(now: Date = Date()) {
        for id in scheduledGoals.filter({ $0.enabled && ($0.nextRun.map { $0 <= now } ?? false) }).map(\.id) {
            guard let item = scheduledGoals.first(where: { $0.id == id }) else { continue }
            // Saved schedules can predate input validation. Keep a bad one for
            // the owner to edit, without running it or retrying every tick.
            do { try item.schedule.validate() } catch {
                guard let i = state.scheduledGoals?.firstIndex(where: { $0.id == id }) else { continue }
                state.scheduledGoals?[i].enabled = false
                state.scheduledGoals?[i].lastError = error.localizedDescription
                logMaintenance("Disabled invalid schedule \(id): \(error.localizedDescription)")
                do { try persist("scheduled_goal.invalid") } catch { errorMessage = "Scheduled goal: " + error.localizedDescription }
                continue
            }
            var after = item
            after.nextRun = item.schedule.occurrence(after: now)
            if after.nextRun == nil { after.enabled = false }
            // A background run doesn't start while the previous one's goal is open (#279).
            if item.background == true, let previous = item.lastGoalID, let goal = state.goals?.first(where: { $0.id == previous }), goal.status != "done",
               let i = state.scheduledGoals?.firstIndex(where: { $0.id == id }) {
                after.lastError = "Skipped the run at \(GoalRepeat.format(now, .dateTime)): the previous run's goal is still open"
                // The open run leaves Background and says so (#295).
                after.skippedRunAt = now; after.skippedRuns = min(Int.max - 1, item.skippedRuns ?? 0) + 1
                state.scheduledGoals?[i] = after
                do { try persist("scheduled_goal.skipped") } catch { errorMessage = "Scheduled goal: " + error.localizedDescription }
                continue
            }
            do { try createScheduledRun(item, at: now, updating: after, reason: "scheduled_goal.ran") } catch {
                // Record the failure and move on to the next time.
                guard let i = state.scheduledGoals?.firstIndex(where: { $0.id == id }) else { continue }
                after.lastRun = now; after.runCount = min(Int.max - 1, item.runCount ?? 0) + 1
                after.lastError = "Couldn't create the goal at \(GoalRepeat.format(now, .dateTime)): \(error.localizedDescription)"
                state.scheduledGoals?[i] = after
                do { try persist("scheduled_goal.failed") } catch { errorMessage = "Scheduled goal: " + error.localizedDescription }
            }
        }
    }

    /// Creates the schedule's goal now, outside its schedule (#227), whether or not
    /// it's on. Its next run and on/off stay as they are; the run counts as its last
    /// run. Throws, leaving the schedule unchanged, when the goal can't be created.
    @discardableResult public func runScheduledGoalNow(_ id: String, now: Date = Date()) throws -> Goal {
        try runScheduledGoalNow(id, goalID: nil, now: now)
    }
    /// The same, giving the new goal `goalID` (the host API's request ID, #266), so a
    /// repeated request can find the goal it created.
    @discardableResult public func runScheduledGoalNow(_ id: String, goalID: String?, now: Date = Date()) throws -> Goal {
        guard let item = scheduledGoals.first(where: { $0.id == id }) else { throw YmuxError.message("Unknown scheduled goal") }
        return try createScheduledRun(item, at: now, updating: item, goalID: goalID, reason: "scheduled_goal.ran_now")
    }

    /// Creates `item`'s goal for a run at `now`, saved together with the schedule as
    /// `after` plus this run (last run, run count, the goal it created).
    @discardableResult private func createScheduledRun(_ item: ScheduledGoal, at now: Date, updating after: ScheduledGoal, goalID: String? = nil, reason: String) throws -> Goal {
        guard let index = scheduledGoals.firstIndex(where: { $0.id == item.id }) else { throw YmuxError.message("Unknown scheduled goal") }
        let before = state.scheduledGoals
        var after = after
        after.lastRun = now; after.runCount = min(Int.max - 1, item.runCount ?? 0) + 1; after.lastError = nil
        after.skippedRunAt = nil; after.skippedRuns = nil
        state.scheduledGoals?[index] = after
        let goal: Goal
        do {
            goal = try createGoal(title: ScheduledGoal.resolve(item.title, at: now), detail: ScheduledGoal.resolve(item.detail, at: now),
                                  projectIDs: item.projectIDs, modelChoice: item.modelChoice, id: goalID, background: item.background == true)
        } catch { state.scheduledGoals = before; throw error }
        if let i = state.scheduledGoals?.firstIndex(where: { $0.id == item.id }) {
            state.scheduledGoals?[i].lastGoalID = goal.id
            do { try persist(reason) } catch { errorMessage = "Scheduled goal: " + error.localizedDescription }
        }
        return goal
    }

    // MARK: Goal manager tools

    static let scheduledGoalToolNames = ["ymux_list_scheduled_goals", "ymux_update_scheduled_goal"]

    func scheduledGoalInfo(_ item: ScheduledGoal) -> Object {
        func time(_ date: Date?) -> Any { date.map { Self.localISO($0) } ?? NSNull() }
        var schedule: Object = ["repeat": item.schedule.kind.rawValue, "start": Self.localISO(item.schedule.start), "summary": item.schedule.summary()]
        if let days = item.schedule.weekdays { schedule["weekdays"] = days.map { GoalRepeat.weekdayNames[$0 - 1] } }
        if let minutes = item.schedule.everyMinutes { schedule["every_minutes"] = minutes }
        return ["schedule_id": item.id, "revision": item.revision, "title": item.title, "description": item.detail, "project_ids": item.projectIDs,
                "provider": item.modelChoice?.provider.rawValue ?? "app default", "model": item.modelChoice?.model ?? "app default", "effort": item.modelChoice?.effort ?? "app default",
                "schedule": schedule, "background": item.background == true, "enabled": item.enabled, "next_run": time(item.nextRun), "last_run": time(item.lastRun),
                "last_goal_id": item.lastGoalID ?? NSNull(), "last_error": item.lastError ?? NSNull(), "runs": item.runCount ?? 0]
    }
    static func localISO(_ date: Date) -> String {
        let formatter = HostISO8601(timeZone: .current)
        return formatter.string(from: date)
    }
    /// ISO 8601 with an offset, or without one for the Mac's local time.
    static func parseScheduleTime(_ text: String) -> Date? {
        if let date = HostISO8601().date(from: text) { return date }
        let local = text.replacingOccurrences(of: "T", with: " ")
        guard local.utf8.count == 16 || local.utf8.count == 19 else { return nil }
        let pattern: GoalRepeat.Format = local.utf8.count == 16 ? .dateTime : .timestamp
        let strategy = Date.ParseStrategy(format: pattern.pattern, locale: Locale(identifier: "en_US_POSIX"),
                                          timeZone: .current, calendar: Calendar(identifier: .gregorian), isLenient: false)
        return try? strategy.parse(local)
    }

    func scheduledGoalTool(_ name: String, args: Object) throws -> Object {
        let clock: Object = ["now": Self.localISO(Date()), "time_zone": TimeZone.current.identifier]
        if name == "ymux_list_scheduled_goals" {
            return clock.merging(["scheduled_goals": scheduledGoals.map(scheduledGoalInfo)]) { a, _ in a }
        }
        let id = string(args["schedule_id"])
        if args["delete"] as? Bool == true {
            guard !id.isEmpty, let revision = args["expected_revision"] as? Int else { throw YmuxError.message("Pass schedule_id and expected_revision to delete") }
            try deleteScheduledGoal(id, expectedRevision: revision)
            return ["status": "deleted", "schedule_id": id]
        }
        if args["run_now"] as? Bool == true {
            guard !id.isEmpty else { throw YmuxError.message("Pass the schedule_id of the scheduled goal to run now") }
            guard Set(args.keys).isSubset(of: ["schedule_id", "expected_revision", "run_now"]) else { throw YmuxError.message("Change a scheduled goal and run it now in separate calls") }
            let goal = try runScheduledGoalNow(id)
            let info = scheduledGoals.first { $0.id == id }.map(scheduledGoalInfo) ?? [:]
            return clock.merging(info) { a, _ in a }.merging(["created_goal_id": goal.id]) { a, _ in a }
        }
        var item: ScheduledGoal
        if id.isEmpty {
            guard args["title"] is String, args["schedule"] is Object else { throw YmuxError.message("A new scheduled goal needs a title and a schedule") }
            item = ScheduledGoal(schedule: GoalRepeat(kind: .once, start: Date()))
        } else {
            guard let existing = scheduledGoals.first(where: { $0.id == id }) else { throw YmuxError.message("Unknown scheduled goal") }
            guard args["expected_revision"] is Int else { throw YmuxError.message("Pass expected_revision from ymux_list_scheduled_goals") }
            item = existing
        }
        if let title = args["title"] as? String { item.title = title }
        if let detail = args["description"] as? String { item.detail = detail }
        if let projects = args["project_ids"] { guard let projects = projects as? [String] else { throw YmuxError.message("project_ids must be a list of project IDs") }; item.projectIDs = projects }
        if args["provider"] != nil || args["model"] != nil || args["effort"] != nil {
            if string(args["provider"]) == "default" { item.modelChoice = nil }
            else {
                guard let provider = AgentProvider(rawValue: string(args["provider"])) else { throw YmuxError.message("Specify provider, model and effort from ymux_list_models, or provider \"default\" for the app default") }
                item.modelChoice = ModelChoice(provider: provider, model: string(args["model"]), effort: string(args["effort"]))
            }
        }
        if let enabled = args["enabled"] as? Bool { item.enabled = enabled }
        if let value = args["background"] {
            guard let flag = value as? Bool else { throw YmuxError.message("background must be true or false") }
            item.background = flag ? true : nil
        }
        if let schedule = args["schedule"] {
            guard let schedule = schedule as? Object, let kind = GoalRepeat.Kind(rawValue: string(schedule["repeat"])) else { throw YmuxError.message("schedule.repeat must be once, daily, weekly or interval") }
            guard let start = Self.parseScheduleTime(string(schedule["start"])) else { throw YmuxError.message("schedule.start must be a date and time, such as 2026-11-04T09:00:00 (local) or with an offset") }
            var days: [Int]?
            if kind == .weekly {
                guard let names = schedule["weekdays"] as? [String] else { throw YmuxError.message("A weekly schedule needs weekdays, such as [\"mon\", \"wed\"]") }
                days = try names.map { name in
                    guard let i = GoalRepeat.weekdayNames.firstIndex(of: String(name.lowercased().prefix(3))) else { throw YmuxError.message("Unknown weekday \(name)") }
                    return i + 1
                }
            }
            item.schedule = GoalRepeat(kind: kind, start: start, weekdays: days, everyMinutes: kind == .interval ? schedule["every_minutes"] as? Int : nil)
        }
        let saved = try saveScheduledGoal(item, expectedRevision: id.isEmpty ? nil : args["expected_revision"] as? Int)
        return clock.merging(scheduledGoalInfo(saved)) { a, _ in a }
    }

    static var scheduledGoalTools: [Object] {
        let text: Object = ["type": "string"], integer: Object = ["type": "integer"], boolean: Object = ["type": "boolean"]
        let schedule: Object = ["type": "object", "properties": ["repeat": ["type": "string", "enum": GoalRepeat.Kind.allCases.map(\.rawValue)], "start": text,
                                                                  "weekdays": ["type": "array", "items": ["type": "string", "enum": GoalRepeat.weekdayNames]], "every_minutes": integer],
                                "required": ["repeat", "start"], "additionalProperties": false]
        func tool(_ name: String, _ description: String, _ props: Object, _ required: [String] = []) -> Object {
            ["name": name, "description": description, "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false]]
        }
        return [
            tool("ymux_list_scheduled_goals", "List the user's scheduled goals (#225): each creates a new goal at its scheduled times, like New goal, while ymux is running. Returns now and time_zone, and for each schedule its schedule_id, revision, title, description, project_ids, provider/model/effort, schedule, background, enabled, next_run, last_run, last_goal_id (the goal its last run created), last_error and runs.", [:]),
            tool("ymux_update_scheduled_goal", """
            Create, change or delete a scheduled goal when the user asks for one. Omit schedule_id to create one: title and schedule are required. To change or delete one, pass schedule_id and expected_revision from ymux_list_scheduled_goals; fields you omit keep their values. Each run creates a goal from the title and description, in project_ids (primary first; empty lets the new goal's lead choose), with provider/model/effort from ymux_list_models as its lead (provider "default", or omitting them on create, uses the app default when the goal is created). {{timestamp}} in the title or description becomes the run's local time as yyyy-mm-dd hh:mm:ss, so goals from repeated runs can be told apart. schedule.repeat: once (at start), daily (every day at start's time of day, from start's day), weekly (the weekdays at start's time of day) or interval (every every_minutes, at least \(GoalRepeat.minimumMinutes), from start). start is ISO 8601 in the user's local time (2026-11-04T09:00:00) or with an offset. background true runs each goal in the background (#279): it's listed out of the way unless it's working or needs the user, its lead closes it when nothing is left for the user, and a run is skipped while the previous run's goal is still open; use it when the user asks for runs they don't want to see or close themselves. enabled false pauses it. A run missed while ymux was closed happens once when it opens. delete true removes it. run_now true with schedule_id (and no changes) creates its goal right away, as an extra run whose next_run stays as it was; it returns created_goal_id. Write the description as a complete goal description: what to do, context and how the lead knows it's done.
            """, ["schedule_id": text, "expected_revision": integer, "title": text, "description": text, "project_ids": ["type": "array", "items": text],
                  "provider": text, "model": text, "effort": text, "schedule": schedule, "background": boolean, "enabled": boolean, "delete": boolean, "run_now": boolean])
        ]
    }
}

extension WorkspaceView {
    public var scheduledGoals: [ScheduledGoal] { state.scheduledGoals ?? [] }
}
