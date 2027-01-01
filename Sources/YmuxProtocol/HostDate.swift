import Foundation

// On Linux, corelibs' DateFormatter and ISO8601DateFormatter bridge TimeZone through
// NSTimeZone._cfObject. It force-unwraps a CF timezone read from the filesystem,
// even for names Swift Foundation already knows from ICU (#543). Format styles use
// Swift Foundation directly. Keep the existing Darwin ISO parser and rounding.
package struct HostISO8601 {
    #if os(Linux)
    private let style: Date.ISO8601FormatStyle

    package init(fractional: Bool = false, timeZone: TimeZone = .gmt) {
        style = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: fractional, timeZone: timeZone)
    }

    package func string(from date: Date) -> String {
        // ISO8601FormatStyle converts the timestamp to an integer. An extreme
        // value from disk must not trap the host when sending the workspace.
        let bounded = date.isHostDate ? date : (date < .distantPast ? Date.distantPast : Date.distantFuture)
        // The wire format rounds to milliseconds. FormatStyle truncates, so
        // even a decoded .999 can otherwise come back as .998.
        return style.format(style.includingFractionalSeconds ? bounded.addingTimeInterval(0.0005) : bounded)
    }

    package func date(from text: String) -> Date? { try? style.parse(text) }
    #else
    private let formatter = ISO8601DateFormatter()

    package init(fractional: Bool = false, timeZone: TimeZone = .gmt) {
        formatter.timeZone = timeZone
        if fractional { formatter.formatOptions.insert(.withFractionalSeconds) }
    }

    package func string(from date: Date) -> String { formatter.string(from: date) }
    package func date(from text: String) -> Date? { formatter.date(from: text) }
    #endif
}

extension Date {
    /// Gregorian years 1 through 9999, including distantPast and distantFuture.
    package var isHostDate: Bool { (-62_135_769_600..<253_402_300_800).contains(timeIntervalSince1970) }
}
