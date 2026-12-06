import Foundation

/// The common snooze times in the Snooze submenu (#331): the sidebar row's menu, the goal
/// page's ⋯ menu and Goal → Snooze in the menu bar, for this Mac's and remote hosts' goals.
/// Times are computed in the calendar's time zone (the Mac's own, in the app) and only
/// future times are offered. Choosing one snoozes the goal at once; Custom… opens the sheet.
public struct SnoozeOption: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable, CaseIterable { case inOneHour, thisMorning, thisEvening, tomorrowMorning, nextMonday }
    public let kind: Kind
    public let date: Date
    /// The menu item's title, naming the time it snoozes until ("Tomorrow, 9:00 AM").
    public let title: String
    public var id: String { kind.rawValue }
}

public enum SnoozeOptions {
    /// The hour each morning option snoozes until, and This Evening's.
    public static let morningHour = 9
    public static let eveningHour = 18
    /// This Morning and This Evening are offered until an hour before them, when In 1 Hour is about the same.
    static let lead: TimeInterval = 3600

    /// - In 1 Hour: an hour from now, to the minute.
    /// - This Morning: 9 AM today, until 8 AM (late at night, Tomorrow would be a day later).
    /// - This Evening: 6 PM today, until 5 PM.
    /// - Tomorrow: 9 AM on the next calendar day, also after midnight (at 1 AM it's the next day's 9 AM).
    /// - Next Monday: 9 AM on the first Monday after today (on a Monday, the one a week later);
    ///   left out on a Sunday, when it would be Tomorrow again.
    public static func options(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> [SnoozeOption] {
        var result: [SnoozeOption] = []
        func add(_ kind: SnoozeOption.Kind, _ date: Date?) {
            guard let date, date > now, !result.contains(where: { $0.date == date }) else { return }
            result.append(SnoozeOption(kind: kind, date: date, title: title(kind, date, calendar: calendar, locale: locale)))
        }
        // Whole minutes, so the title and the stored time agree.
        let hour = now.addingTimeInterval(3600)
        add(.inOneHour, calendar.dateInterval(of: .minute, for: hour)?.start ?? hour)
        let today = calendar.startOfDay(for: now)
        if let morning = at(morningHour, on: today, calendar), now < morning.addingTimeInterval(-lead) { add(.thisMorning, morning) }
        if let evening = at(eveningHour, on: today, calendar), now < evening.addingTimeInterval(-lead) { add(.thisEvening, evening) }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today).map { calendar.startOfDay(for: $0) }
        add(.tomorrowMorning, tomorrow.flatMap { at(morningHour, on: $0, calendar) })
        // Weekday 2 is Monday in the Gregorian calendar, whatever the first weekday is.
        let monday = calendar.nextDate(after: today.addingTimeInterval(1), matching: DateComponents(weekday: 2), matchingPolicy: .nextTime)
            .flatMap { calendar.isDate($0, inSameDayAs: today) ? nil : $0 }
        add(.nextMonday, monday.flatMap { at(morningHour, on: calendar.startOfDay(for: $0), calendar) })
        return result
    }

    private static func at(_ hour: Int, on day: Date, _ calendar: Calendar) -> Date? {
        calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day, matchingPolicy: .nextTime, repeatedTimePolicy: .first, direction: .forward)
    }

    static func title(_ kind: SnoozeOption.Kind, _ date: Date, calendar: Calendar, locale: Locale) -> String {
        var time = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        time.capitalizationContext = .middleOfSentence
        var day = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day()
        day.capitalizationContext = .middleOfSentence
        switch kind {
        case .inOneHour: return "In 1 Hour (\(date.formatted(time)))"
        case .thisMorning: return "This Morning, \(date.formatted(time))"
        case .thisEvening: return "This Evening, \(date.formatted(time))"
        case .tomorrowMorning: return "Tomorrow, \(date.formatted(time))"
        case .nextMonday: return "Next Monday, \(date.formatted(day)), \(date.formatted(time))"
        }
    }
}
