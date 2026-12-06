import XCTest
@testable import YmuxCore

/// The Snooze submenu's common times (#331), with a fixed clock, time zone and locale.
final class SnoozeOptionsTests: XCTestCase {
    private let locale = Locale(identifier: "en_US")
    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        calendar.firstWeekday = 2  // A Monday-first locale mustn't change which day is Monday.
        return calendar
    }
    private func date(_ text: String, _ calendar: Calendar) -> Date {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = calendar.timeZone; f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: text)!
    }
    private func local(_ date: Date, _ calendar: Calendar) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = calendar.timeZone; f.dateFormat = "EEE yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }
    /// ICU puts a narrow no-break space before AM/PM; compare with plain spaces.
    private func plain(_ s: String) -> String { s.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ") }
    private func options(_ now: String, _ zone: String = "America/Los_Angeles") -> [(SnoozeOption.Kind, String, String)] {
        let calendar = calendar(zone)
        return SnoozeOptions.options(now: date(now, calendar), calendar: calendar, locale: locale).map { ($0.kind, local($0.date, calendar), plain($0.title)) }
    }

    func testWeekdayAfternoon() {
        // Friday 2026-11-13, 14:20.
        let o = options("2026-11-13 14:20:45")
        XCTAssertEqual(o.map(\.0), [.inOneHour, .thisEvening, .tomorrowMorning, .nextMonday])
        XCTAssertEqual(o.map(\.1), ["Fri 2026-11-13 15:20", "Fri 2026-11-13 18:00", "Sat 2026-11-14 09:00", "Mon 2026-11-16 09:00"])
        XCTAssertEqual(o.map(\.2), ["In 1 Hour (3:20 PM)", "This Evening, 6:00 PM", "Tomorrow, 9:00 AM", "Next Monday, Nov 16, 9:00 AM"])
    }

    func testEveningIsLeftOutWithinAnHourOfIt() {
        XCTAssertEqual(options("2026-11-13 16:59:00").map(\.0), [.inOneHour, .thisEvening, .tomorrowMorning, .nextMonday])
        XCTAssertEqual(options("2026-11-13 17:00:00").map(\.0), [.inOneHour, .tomorrowMorning, .nextMonday])
        XCTAssertEqual(options("2026-11-13 22:00:00").map(\.0), [.inOneHour, .tomorrowMorning, .nextMonday])
    }

    func testAfterMidnightTomorrowIsTheNextCalendarDayAndThisMorningIsOffered() {
        // 1 AM Wednesday: Tomorrow is Thursday 9 AM; This Morning is Wednesday 9 AM.
        let o = options("2026-11-11 01:00:00")
        XCTAssertEqual(o.map(\.0), [.inOneHour, .thisMorning, .thisEvening, .tomorrowMorning, .nextMonday])
        XCTAssertEqual(o.first { $0.0 == .thisMorning }?.1, "Wed 2026-11-11 09:00")
        XCTAssertEqual(o.first { $0.0 == .thisMorning }?.2, "This Morning, 9:00 AM")
        XCTAssertEqual(o.first { $0.0 == .tomorrowMorning }?.1, "Thu 2026-11-12 09:00")
        XCTAssertEqual(o.first { $0.0 == .thisEvening }?.1, "Wed 2026-11-11 18:00")
    }

    func testThisMorningIsLeftOutWithinAnHourOfNine() {
        XCTAssertTrue(options("2026-11-12 07:59:00").contains { $0.0 == .thisMorning })
        XCTAssertFalse(options("2026-11-12 08:00:00").contains { $0.0 == .thisMorning })
        XCTAssertFalse(options("2026-11-12 09:30:00").contains { $0.0 == .thisMorning })
    }

    func testOnMondayNextMondayIsAWeekLaterEvenBeforeNine() {
        for now in ["2026-11-16 07:30:00", "2026-11-16 10:00:00"] {
            XCTAssertEqual(options(now).first { $0.0 == .nextMonday }?.1, "Mon 2026-11-23 09:00", now)
        }
    }

    func testOnSundayNextMondayIsTomorrowSoItIsShownOnce() {
        let o = options("2026-11-15 11:00:00")
        XCTAssertEqual(o.map(\.0), [.inOneHour, .thisEvening, .tomorrowMorning])
        XCTAssertEqual(o.last?.1, "Mon 2026-11-16 09:00")
    }

    func testSaturdayGoesToTheComingMonday() {
        XCTAssertEqual(options("2026-11-14 09:30:00").first { $0.0 == .nextMonday }?.1, "Mon 2026-11-16 09:00")
    }

    func testEveryOptionIsInTheFutureAndInOneHourIsWholeMinutes() {
        let calendar = calendar("America/Los_Angeles")
        var now = date("2026-11-09 00:00:00", calendar)
        for _ in 0..<(7 * 48) {
            let o = SnoozeOptions.options(now: now, calendar: calendar, locale: locale)
            XCTAssertTrue(o.allSatisfy { $0.date > now }, local(now, calendar))
            XCTAssertEqual(Set(o.map(\.date)).count, o.count)
            let hour = o.first { $0.kind == .inOneHour }!.date
            XCTAssertEqual(hour.timeIntervalSince1970.truncatingRemainder(dividingBy: 60), 0)
            XCTAssertLessThanOrEqual(hour.timeIntervalSince(now), 3600); XCTAssertGreaterThan(hour.timeIntervalSince(now), 3540)
            now = now.addingTimeInterval(1800 + 17)
        }
    }

    func testTimesFollowTheCalendarsTimeZone() {
        // The same instant is Friday afternoon in Los Angeles and Saturday morning in Tokyo.
        let la = calendar("America/Los_Angeles")
        let now = date("2026-11-13 14:20:00", la)
        let tokyo = calendar("Asia/Tokyo")
        let o = SnoozeOptions.options(now: now, calendar: tokyo, locale: locale)
        XCTAssertEqual(local(now, tokyo), "Sat 2026-11-14 07:20")
        XCTAssertEqual(o.map { local($0.date, tokyo) }, ["Sat 2026-11-14 08:20", "Sat 2026-11-14 09:00", "Sat 2026-11-14 18:00", "Sun 2026-11-15 09:00", "Mon 2026-11-16 09:00"])
    }

    func testDaylightSavingChangeKeepsNineOClock() {
        // US clocks go back at 2 AM on Sunday 2026-11-01; Saturday's "Tomorrow" is still 9 AM local,
        // 26 hours after Saturday 8 AM.
        let calendar = calendar("America/Los_Angeles")
        let now = date("2026-10-31 08:00:00", calendar)
        let o = SnoozeOptions.options(now: now, calendar: calendar, locale: locale)
        let tomorrow = o.first { $0.kind == .tomorrowMorning }!.date
        XCTAssertEqual(local(tomorrow, calendar), "Sun 2026-11-01 09:00")
        XCTAssertEqual(tomorrow.timeIntervalSince(now), 26 * 3600)
        // In 1 Hour is an hour of real time across the change: 1:30 PDT → 1:30 PST.
        let early = date("2026-11-01 01:30:00", calendar)
        let hour = SnoozeOptions.options(now: early, calendar: calendar, locale: locale).first { $0.kind == .inOneHour }!.date
        XCTAssertEqual(hour.timeIntervalSince(early), 3600)
    }

    func testTitlesFollowTheLocalesClock() {
        let calendar = calendar("Europe/Berlin")
        let o = SnoozeOptions.options(now: date("2026-11-13 14:20:00", calendar), calendar: calendar, locale: Locale(identifier: "en_GB"))
        // ICU versions differ on "9:00" vs "09:00" for en_GB; the 24-hour clock and day-month order are what matter.
        let titles = o.map { plain($0.title) }
        XCTAssertEqual(Array(titles.prefix(2)), ["In 1 Hour (15:20)", "This Evening, 18:00"])
        XCTAssertTrue(titles[2].hasPrefix("Tomorrow, ") && titles[2].hasSuffix("9:00") && !titles[2].contains("AM"), titles[2])
        XCTAssertTrue(titles[3].hasPrefix("Next Monday, 16 Nov, ") && titles[3].hasSuffix("9:00"), titles[3])
    }
}
