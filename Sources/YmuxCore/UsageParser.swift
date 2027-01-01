import Foundation
import YmuxProtocol

enum UsageParser {
    typealias Window = HostAPI.UsageLimits.Window

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, String(cString: n.objCType) != "c", n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private static func reset(_ value: Any?) -> Date? {
        if let epoch = number(value), epoch > 0, epoch < 253402300800 { return Date(timeIntervalSince1970: epoch) }
        let text = string(value)
        return (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true)))
    }

    static func codex(_ response: Object) -> [Window] {
        let primary = object(response["rateLimits"] ?? response["rate_limits"])
        let buckets = object(response["rateLimitsByLimitId"] ?? response["rate_limits_by_limit_id"])
        let primaryID = string(primary["limitId"] ?? primary["limit_id"])
        func windows(_ limits: Object, id: String) -> [Window] {
            let name = string(limits["limitName"] ?? limits["limit_name"])
            let group = name.isEmpty ? id : name
            return ["primary", "secondary"].compactMap { key in
                let data = object(limits[key])
                guard let used = number(data["usedPercent"] ?? data["used_percent"]), used >= 0 else { return nil }
                let minutes = (data["windowDurationMins"] ?? data["window_duration_mins"]) as? Int
                let label: String
                switch minutes {
                case 300: label = "5h"
                case 10080: label = "Weekly"
                case let n?: label = n % 60 == 0 ? "\(n / 60)h" : "\(n)m"
                case nil: label = key == "primary" ? "5h" : "Weekly"
                }
                return Window(group: group.isEmpty || group == "codex" ? nil : group, label: label,
                              remainingPercent: Int(max(0, 100 - used).rounded()), resetsAt: reset(data["resetsAt"] ?? data["resets_at"]))
            }
        }
        let id = primaryID.isEmpty ? "codex" : primaryID
        var result = windows(primary, id: id)
        // Merge only within the default bucket. A separate model family may
        // have the same window labels, even when it sorts ahead of "codex".
        let existing = Set(result.map(\.label))
        result += windows(object(buckets[id]), id: id).filter { !existing.contains($0.label) }
        for key in buckets.keys.sorted() where key != id {
            result += windows(object(buckets[key]), id: key)
        }
        return result
    }

    static func agy(_ data: Data) throws -> [Window] {
        guard let report = try? JSONSerialization.jsonObject(with: data) as? Object,
              report["status"] == nil || string(report["status"]) == "SUCCESS" else {
            throw YmuxError.message("agy usage failed. Check agy login.")
        }
        let command = object(report["command"])
        guard command["name"] == nil || string(command["name"]) == "usage",
              let groups = object(command["data"])["groups"] as? [Object] else {
            throw YmuxError.message("Unrecognized agy usage report.")
        }
        var result: [Window] = []
        for group in groups {
            let name = (group["display_name"] ?? group["displayName"] ?? group["name"]) as? String
            for bucket in group["buckets"] as? [Object] ?? [] {
                let remaining = object(bucket["remaining"])
                let value = bucket["remaining_fraction"] ?? bucket["remainingFraction"] ?? remaining["remaining_fraction"] ?? remaining["remainingFraction"]
                guard bucket["disabled"] as? Bool != true, let fraction = number(value), (0...1).contains(fraction) else { continue }
                let hints = ["window", "bucket_id", "id", "display_name", "name"].map { string(bucket[$0]).lowercased() }.joined(separator: " ")
                let label: String
                if hints.contains("week") || hints.contains("7d") { label = "Weekly" }
                else if hints.range(of: #"session|(?:5|five)[ _-]*h"#, options: .regularExpression) != nil { label = "5h" }
                else { continue }
                result.append(Window(group: name, label: label, remainingPercent: Int((fraction * 100).rounded()),
                                     resetsAt: reset(bucket["reset_time"] ?? bucket["resetTime"] ?? bucket["resets_at"])))
            }
        }
        return result
    }

    /// Only read percentages within the quota panel, never the context meter,
    /// extra spend or the following breakdown of contributions by tool.
    static func claude(_ text: String, now: Date = Date()) -> [Window] {
        var stream = TerminalStream()
        stream.feed(text.utf8)
        let output = stream.text(characters: 32_000)
        let header = #"(?i)current\s*(session|week(?:\s*\([^)]{1,55}\))?)|extra\s*usage|what.s\s*contributing|usage\s*insights|esc\s*to\s*(?:cancel|close|exit)"#
        guard let regex = try? NSRegularExpression(pattern: header) else { return [] }
        let matches = regex.matches(in: output, range: NSRange(output.startIndex..., in: output))
        let source = output as NSString
        var result: [Window] = []
        for (i, match) in matches.enumerated() {
            guard match.range(at: 1).location != NSNotFound else { continue }
            let title = source.substring(with: match.range(at: 1))
            let session = title.lowercased() == "session"
            let name = title.split(separator: "(").dropFirst().first.map { String($0.dropLast()) }
            let group = name?.lowercased().filter(\.isLetter) == "allmodels" ? nil : name
            let start = NSMaxRange(match.range)
            let end = i + 1 < matches.count ? matches[i + 1].range.location : source.length
            let row = source.substring(with: NSRange(location: start, length: min(end - start, 400)))
            guard let percent = row.firstMatch(of: #/(?i)(?:^|[^\d.])(\d{1,3}(?:\.\d+)?)\s*%\s*(used|left|remaining|available|spent|consumed)/#),
                  let value = Double(percent.1), value <= 100 else { continue }
            let remaining = ["used", "spent", "consumed"].contains(percent.2.lowercased()) ? 100 - value : value
            let window = Window(group: group, label: session ? "5h" : "Weekly", remainingPercent: Int(remaining.rounded()),
                                resetsAt: claudeReset(row, now: now))
            result.removeAll { $0.label == window.label && $0.group == window.group }
            result.append(window)
        }
        return result
    }

    /// Parse the CLI's wall clock in the named time zone, rolling over midnight
    /// and New Year. Missing or unrecognizable dates stay unknown.
    static func claudeReset(_ row: String, now: Date) -> Date? {
        let text = row.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if let relative = text.firstMatch(of: #/(?i)resets?\s+in\s+(?:(\d+)\s*h(?:ours?)?\s*)?(?:(\d+)\s*m(?:inutes?)?)?/#),
           relative.1 != nil || relative.2 != nil {
            let hours = Double(relative.1 ?? "0") ?? 0, minutes = Double(relative.2 ?? "0") ?? 0
            guard hours <= 168, minutes <= 10080 else { return nil }
            return now.addingTimeInterval(hours * 3600 + minutes * 60)
        }
        guard let m = text.firstMatch(of: #/(?i)resets?\s*:?\s*(?:(\w{3,9})\s*(\d{1,2}),?\s*(?:(\d{4}),?\s*)?)?(?:at\s*)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?(?:\s*\(([\w+\/_-]+)\))?/#) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        if let zone = m.7.map(String.init) {
            guard let timeZone = TimeZone(identifier: zone) ?? TimeZone(abbreviation: zone) else { return nil }
            calendar.timeZone = timeZone
        }
        guard var hour = Int(m.4), hour < 24, let minute = Int(m.5 ?? "0"), minute < 60, m.6 != nil || m.5 != nil else { return nil }
        if let period = m.6 {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (period.lowercased() == "pm" ? 12 : 0)
        }
        var parts = DateComponents(hour: hour, minute: minute, second: 0)
        if let month = m.1 {
            let names = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
            guard let index = names.firstIndex(of: month.prefix(3).lowercased()), let day = m.2.flatMap({ Int($0) }) else { return nil }
            parts.month = index + 1
            parts.day = day
            parts.year = m.3.flatMap { Int($0) }
        }
        return calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime)
    }
}
