import Foundation

// MARK: - Formatting Helpers

public enum FeedFormatting {
    private static let uuidRegex = try! NSRegularExpression(
        pattern: #"([0-9A-Fa-f]{8})-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#
    )
    private static let ymuxMCPServerRegex = try! NSRegularExpression(
        pattern: #"^ymux_[0-9A-Fa-f]{6,}$"#
    )
    private static let userHomePrefixRegex = try! NSRegularExpression(
        pattern: #"^/(?:Users|home)/[^/]+"#
    )

    public static func shortenUUIDs(_ text: String) -> String {
        guard text.contains("-") else { return text }
        let ns = text as NSString
        return uuidRegex.stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: "$1…"
        )
    }

    public static func simplifyMCPServer(_ server: String) -> String {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let ns = trimmed as NSString
        if ymuxMCPServerRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
            return "ymux"
        }
        return trimmed
    }

    public static func simplifyMCPToolName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ymux_"), trimmed.count > 5 {
            return String(trimmed.dropFirst(5))
        }
        return trimmed
    }

    /// Shortens an absolute file path to its directory form `~/…/LastTwo` with UUIDs compacted.
    public static func shortenDirectory(_ path: String, homeDirectory: String? = nil) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var normalized = trimmed
        if let home = homeDirectory, !home.isEmpty, normalized.hasPrefix(home) {
            let after = normalized.dropFirst(home.count)
            if after.isEmpty || after.first == "/" {
                normalized = "~" + after
            }
        } else {
            let ns = normalized as NSString
            normalized = userHomePrefixRegex.stringByReplacingMatches(
                in: normalized,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "~"
            )
        }
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return shortenUUIDs(normalized) }
        let dirParts = Array(parts.dropLast())
        let compacted: String
        if dirParts.count > 4 {
            let first = dirParts[0].isEmpty ? "" : dirParts[0]
            compacted = ([first, "…"] + dirParts.suffix(2)).joined(separator: "/")
        } else {
            compacted = dirParts.joined(separator: "/")
        }
        return shortenUUIDs(compacted)
    }

    public static func formatByteCount(_ bytes: Int) -> String {
        let clamped = max(0, bytes)
        if clamped < 1_000 {
            return clamped == 1 ? "1 byte" : "\(clamped) bytes"
        }
        if clamped < 1_000_000 {
            let kb = Int((Double(clamped) / 1_000.0).rounded())
            return "\(max(1, kb)) KB"
        }
        let mb = Double(clamped) / 1_000_000.0
        let tenths = Int((mb * 10.0).rounded())
        if tenths % 10 == 0 {
            return "\(tenths / 10) MB"
        }
        return "\(tenths / 10).\(tenths % 10) MB"
    }

    public static func formatCount(_ count: Int) -> String {
        let negative = count < 0
        let digits = String(abs(count))
        guard digits.count > 3 else { return negative ? "-\(digits)" : digits }
        var out = ""
        out.reserveCapacity(digits.count + digits.count / 3)
        let rem = digits.count % 3
        for (i, ch) in digits.enumerated() {
            if i > 0 && (i - rem) % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return negative ? "-\(out)" : out
    }

    /// Formats a step timestamp concisely: time-only on the same day (`12:41 PM`),
    /// month + day + time across days in the same year (`Dec 28, 12:41 PM`),
    /// and full medium date + short time across years.
    public static func formatTimestamp(
        _ date: Date,
        relativeTo reference: Date = Date(),
        calendar: Calendar = .current,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        var cal = calendar
        cal.timeZone = timeZone
        let time = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: cal, timeZone: timeZone)
        if cal.isDate(date, inSameDayAs: reference) { return time.format(date) }
        if cal.component(.year, from: date) == cal.component(.year, from: reference) {
            return time.month(.abbreviated).day().format(date)
        }
        return Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, calendar: cal, timeZone: timeZone).format(date)
    }

    /// Full date and time including seconds, for hover tooltips (`.help`).
    public static func formatFullTimestamp(
        _ date: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, calendar: locale.calendar, timeZone: timeZone).format(date)
    }

    /// Tooltip string for a grouped work block spanning one or more timestamps.
    public static func formatTimestampRange(
        start: Date,
        end: Date,
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> String {
        let startText = formatFullTimestamp(start, locale: locale, timeZone: timeZone)
        if abs(end.timeIntervalSince(start)) >= 1 {
            let endText = formatFullTimestamp(end, locale: locale, timeZone: timeZone)
            return "\(startText) – \(endText)"
        }
        return startText
    }

    public struct ToolParts: Equatable, Sendable {
        public let verb: String
        public let object: String
        public let secondary: String
        public let objectIsMonospace: Bool
        public let fullTarget: String?
    }

    public static func toolRowParts(for item: AgentFeedItem, homeDirectory: String? = nil) -> ToolParts {
        let name = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (item.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = (item.subtitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let diffPath = (item.diffPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if name == "read_file" || title.hasPrefix("Read ") {
            let path = !subtitle.isEmpty ? subtitle : (!diffPath.isEmpty ? diffPath : "")
            let base: String
            if title.hasPrefix("Read "), title.count > 5 {
                base = String(title.dropFirst(5))
            } else if !path.isEmpty {
                base = URL(fileURLWithPath: path).lastPathComponent
            } else {
                base = title.isEmpty ? "file" : title
            }
            return ToolParts(
                verb: "Read",
                object: shortenUUIDs(base),
                secondary: path.isEmpty ? "" : shortenDirectory(path, homeDirectory: homeDirectory),
                objectIsMonospace: true,
                fullTarget: path.isEmpty ? nil : path
            )
        }

        if name == "edit_file" || name == "write_file" || item.diffNew != nil || title.hasPrefix("Edit ") || title.hasPrefix("Write ") {
            let isWrite = name == "write_file" || title.hasPrefix("Write ")
            let path = !diffPath.isEmpty ? diffPath : subtitle
            let base: String
            if title.hasPrefix("Edit "), title.count > 5 {
                base = String(title.dropFirst(5))
            } else if title.hasPrefix("Write "), title.count > 6 {
                base = String(title.dropFirst(6))
            } else if !path.isEmpty {
                base = URL(fileURLWithPath: path).lastPathComponent
            } else {
                base = title.isEmpty ? "file" : title
            }
            return ToolParts(
                verb: isWrite ? "Wrote" : "Edited",
                object: shortenUUIDs(base),
                secondary: path.isEmpty ? "" : shortenDirectory(path, homeDirectory: homeDirectory),
                objectIsMonospace: true,
                fullTarget: path.isEmpty ? nil : path
            )
        }

        if name == "call_mcp_tool" {
            let toolName = title.isEmpty ? "MCP tool" : simplifyMCPToolName(title)
            let server = simplifyMCPServer(subtitle)
            return ToolParts(
                verb: "Called",
                object: shortenUUIDs(toolName),
                secondary: server,
                objectIsMonospace: true,
                fullTarget: subtitle.isEmpty ? nil : (title.isEmpty ? subtitle : "\(simplifyMCPServer(subtitle)) · \(title)")
            )
        }

        if name == "run_command" {
            let obj = title.isEmpty ? "Run command" : title
            return ToolParts(
                verb: "Ran",
                object: obj,
                secondary: subtitle,
                objectIsMonospace: false,
                fullTarget: subtitle.isEmpty ? nil : subtitle
            )
        }

        if name == "search_web" {
            let query = subtitle.isEmpty ? (title.isEmpty ? "Web" : title) : subtitle
            return ToolParts(
                verb: "Searched",
                object: query,
                secondary: "",
                objectIsMonospace: false,
                fullTarget: subtitle.isEmpty ? nil : subtitle
            )
        }

        let displayObject = simplifyMCPToolName(title.isEmpty ? (name.isEmpty ? "Tool" : name) : title)
        let sec: String
        if subtitle.hasPrefix("/") {
            sec = shortenDirectory(subtitle, homeDirectory: homeDirectory)
        } else {
            sec = simplifyMCPServer(subtitle)
        }
        return ToolParts(
            verb: "Called",
            object: shortenUUIDs(displayObject),
            secondary: sec,
            objectIsMonospace: true,
            fullTarget: subtitle.isEmpty ? nil : subtitle
        )
    }
}

// MARK: - User Message Attachment Stripping

public struct FeedAttachment: Equatable, Identifiable, Sendable {
    public var id: String { target }
    public let target: String
    public let displayName: String
    public let isImage: Bool
    /// Resolved ONLY against controlled attachment directories on the local host; never from raw prompt text.
    public let localURL: URL?

    public init(target: String, displayName: String, isImage: Bool, localURL: URL?) {
        self.target = target
        self.displayName = displayName
        self.isImage = isImage
        self.localURL = localURL
    }
}

public struct UserMessagePresentation: Equatable, Sendable {
    /// Prompt including the original prefix, links and attachment footer.
    public let cleanedText: String
    public let applicationContext: String?
    public let attachments: [FeedAttachment]

    public init(cleanedText: String, attachments: [FeedAttachment], applicationContext: String? = nil) {
        self.applicationContext = applicationContext
        self.cleanedText = cleanedText
        self.attachments = attachments
    }

    private static let footerHeader = "Files the user attached, which you can read at these paths:"
    private static let assetLinkRegex = try! NSRegularExpression(
        pattern: #"(!?)\[([^\]\n]*)\]\((assets/[^\s)]+)\)"#
    )
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif"
    ]

    /// Identify attachments without rewriting the prompt. Only a complete trailing context folds separately.
    /// Local file resolution is strictly bounded to `attachmentDirectories` via `DiscussionAssets.attachmentFile`.
    public static func parse(
        _ rawText: String,
        attachmentDirectories: [URL] = [],
        isRemote: Bool = false
    ) -> UserMessagePresentation {
        var prompt = rawText
        var context: String?
        if let opening = rawText.range(of: "\n\n<ymux-application-context>\n", options: .backwards),
           rawText.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("\n</ymux-application-context>") {
            prompt = String(rawText[..<opening.lowerBound])
            context = String(rawText[opening.lowerBound...].dropFirst(2))
        }
        func presentation(_ attachments: [FeedAttachment] = []) -> Self {
            Self(cleanedText: prompt, attachments: attachments, applicationContext: context)
        }
        guard prompt.contains("assets/") else { return presentation() }
        let normalized = prompt.replacingOccurrences(of: "\r\n", with: "\n")
        let codeRanges = excludedCodeRanges(in: normalized)

        // 1. Check for a validated generated trailing footer outside code blocks.
        var footerStartUTF16: Int? = nil
        var footerTargets: [String] = []
        var hasValidFooter = false

        let ns = normalized as NSString
        var searchRange = NSRange(location: 0, length: ns.length)
        var lastHeaderRange: NSRange? = nil
        while searchRange.length > 0 {
            let found = ns.range(of: footerHeader, options: [], range: searchRange)
            guard found.location != NSNotFound else { break }
            let atLineStart = found.location == 0 || ns.character(at: found.location - 1) == 10
            if atLineStart && !overlaps(found, with: codeRanges) {
                lastHeaderRange = found
            }
            let nextLoc = found.location + found.length
            searchRange = NSRange(location: nextLoc, length: ns.length - nextLoc)
        }

        if let headerRange = lastHeaderRange {
            let afterHeader = headerRange.location + headerRange.length
            let tail = ns.substring(from: afterHeader)
            if tail.hasPrefix("\n") {
                let tailLines = tail.dropFirst().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                var parsedMappings: [String: String] = [:]
                var orderedTargets: [String] = []
                var valid = true
                var sawAnyLine = false

                for line in tailLines {
                    let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                    if trimmedLine.isEmpty { continue }
                    sawAnyLine = true
                    guard trimmedLine.hasPrefix("- "),
                          let sep = trimmedLine.range(of: " is ", range: trimmedLine.index(trimmedLine.startIndex, offsetBy: 2)..<trimmedLine.endIndex) else {
                        valid = false
                        break
                    }
                    let target = String(trimmedLine[trimmedLine.index(trimmedLine.startIndex, offsetBy: 2)..<sep.lowerBound])
                        .trimmingCharacters(in: .whitespaces)
                    let path = String(trimmedLine[sep.upperBound...]).trimmingCharacters(in: .whitespaces)
                    guard !path.isEmpty,
                          DiscussionAssets.attachmentURL(target) != nil else {
                        valid = false
                        break
                    }
                    if let existingPath = parsedMappings[target] {
                        if existingPath != path {
                            valid = false // ambiguous duplicate mapping
                            break
                        }
                    } else {
                        parsedMappings[target] = path
                        orderedTargets.append(target)
                    }
                }

                if valid && sawAnyLine && !orderedTargets.isEmpty {
                    hasValidFooter = true
                    footerTargets = orderedTargets
                    // Walk back over leading blank lines before the header.
                    var cut = headerRange.location
                    while cut > 0 && ns.character(at: cut - 1) == 10 {
                        cut -= 1
                    }
                    footerStartUTF16 = cut
                }
            }
        }

        let bodyUTF16End = footerStartUTF16 ?? ns.length
        let bodyNS = ns.substring(to: bodyUTF16End) as NSString
        let bodyText = bodyNS as String

        // 2. Locate markdown asset links in the body outside code spans/fences.
        struct LinkMatch {
            let isBang: Bool
            let label: String
            let target: String
        }
        let bodyMatches: [LinkMatch] = assetLinkRegex
            .matches(in: bodyText, range: NSRange(location: 0, length: bodyNS.length))
            .compactMap { m in
                guard !overlaps(m.range, with: codeRanges) else { return nil }
                let target = bodyNS.substring(with: m.range(at: 3))
                guard DiscussionAssets.attachmentURL(target) != nil else { return nil }
                let isBang = bodyNS.substring(with: m.range(at: 1)) == "!"
                let label = bodyNS.substring(with: m.range(at: 2))
                return LinkMatch(isBang: isBang, label: label, target: target)
            }

        let bodyTargetSet = Set(bodyMatches.map(\.target))

        var eligibleTargets = Set<String>()
        if hasValidFooter && footerTargets.allSatisfy({ bodyTargetSet.contains($0) }) {
            eligibleTargets.formUnion(footerTargets)
        }

        // Also allow controlled local files referenced directly by `assets/…` links when local.
        let resolvedLocalByTarget: [String: URL] = {
            guard !isRemote && !attachmentDirectories.isEmpty else { return [:] }
            var map: [String: URL] = [:]
            for match in bodyMatches {
                guard map[match.target] == nil,
                      let assetURL = DiscussionAssets.attachmentURL(match.target) else { continue }
                for dir in attachmentDirectories {
                    if let file = DiscussionAssets.attachmentFile(assetURL, directory: dir) {
                        map[match.target] = file
                        break
                    }
                }
            }
            return map
        }()

        eligibleTargets.formUnion(resolvedLocalByTarget.keys)

        // Keep one thumbnail per target, in source order.
        var seenTargets = Set<String>()
        var attachments: [FeedAttachment] = []
        for match in bodyMatches where eligibleTargets.contains(match.target) {
            guard seenTargets.insert(match.target).inserted else { continue }
            let baseName = URL(fileURLWithPath: match.target).lastPathComponent
            let ext = URL(fileURLWithPath: match.target).pathExtension.lowercased()
            let isImage = match.isBang || imageExtensions.contains(ext)
            let trimmedLabel = match.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawName: String
            if isImage || trimmedLabel.isEmpty || trimmedLabel.caseInsensitiveCompare("Image") == .orderedSame {
                rawName = baseName
            } else {
                rawName = trimmedLabel
            }
            attachments.append(FeedAttachment(
                target: match.target,
                displayName: FeedFormatting.shortenUUIDs(rawName),
                isImage: isImage,
                localURL: isRemote ? nil : resolvedLocalByTarget[match.target]
            ))
        }

        return presentation(attachments)
    }

    /// Computes UTF-16 ranges covered by fenced code blocks and inline backtick code spans.
    private static func excludedCodeRanges(in text: String) -> [NSRange] {
        var ranges: [NSRange] = []
        let ns = text as NSString
        let length = ns.length
        var i = 0
        var inFence = false
        var fenceChar: UInt16 = 0
        var fenceCount = 0
        var fenceStart = 0

        while i < length {
            let lineStart = i
            var lineEnd = i
            while lineEnd < length && ns.character(at: lineEnd) != 10 {
                lineEnd += 1
            }
            let nextLine = lineEnd < length ? lineEnd + 1 : lineEnd

            // Check up to 3 leading spaces for fence.
            var p = lineStart
            var spaces = 0
            while p < lineEnd && ns.character(at: p) == 32 && spaces < 4 {
                p += 1
                spaces += 1
            }
            let ch = p < lineEnd ? ns.character(at: p) : 0
            if spaces < 4 && (ch == 96 || ch == 126) { // ` or ~
                var run = 0
                while p + run < lineEnd && ns.character(at: p + run) == ch {
                    run += 1
                }
                if run >= 3 {
                    if !inFence {
                        inFence = true
                        fenceChar = ch
                        fenceCount = run
                        fenceStart = lineStart
                        i = nextLine
                        continue
                    } else if ch == fenceChar && run >= fenceCount {
                        // Closing fence must have only spaces after markers.
                        var rest = p + run
                        var onlySpaces = true
                        while rest < lineEnd {
                            let c = ns.character(at: rest)
                            if c != 32 && c != 9 { onlySpaces = false; break }
                            rest += 1
                        }
                        if onlySpaces {
                            ranges.append(NSRange(location: fenceStart, length: nextLine - fenceStart))
                            inFence = false
                            i = nextLine
                            continue
                        }
                    }
                }
            }

            if !inFence {
                // Scan inline code spans within this line.
                var k = lineStart
                while k < lineEnd {
                    if ns.character(at: k) == 96 { // `
                        let spanStart = k
                        var ticks = 0
                        while k < lineEnd && ns.character(at: k) == 96 {
                            ticks += 1
                            k += 1
                        }
                        var scan = k
                        var closed = false
                        while scan < lineEnd {
                            if ns.character(at: scan) == 96 {
                                var closeTicks = 0
                                while scan + closeTicks < lineEnd && ns.character(at: scan + closeTicks) == 96 {
                                    closeTicks += 1
                                }
                                if closeTicks == ticks {
                                    let end = scan + closeTicks
                                    ranges.append(NSRange(location: spanStart, length: end - spanStart))
                                    k = end
                                    closed = true
                                    break
                                }
                                scan += closeTicks
                            } else {
                                scan += 1
                            }
                        }
                        if !closed { break }
                    } else {
                        k += 1
                    }
                }
            }
            i = nextLine
        }

        if inFence {
            ranges.append(NSRange(location: fenceStart, length: length - fenceStart))
        }
        return ranges
    }

    private static func overlaps(_ range: NSRange, with ranges: [NSRange]) -> Bool {
        let start = range.location
        let end = range.location + range.length
        for r in ranges {
            if start < r.location + r.length && end > r.location {
                return true
            }
        }
        return false
    }
}

// MARK: - Line-Level Diff

public struct FeedDiff: Equatable, Sendable {
    public struct Line: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case context
            case added
            case removed
        }
        public let id: Int
        public let kind: Kind
        public let text: String

        public var prefix: String {
            switch kind {
            case .context: return " "
            case .added: return "+"
            case .removed: return "-"
            }
        }

        public init(id: Int, kind: Kind, text: String) {
            self.id = id
            self.kind = kind
            self.text = text
        }
    }

    public let addedCount: Int
    public let removedCount: Int
    public let lines: [Line]
    public let truncatedLineCount: Int
    public let isApproximate: Bool

    public init(addedCount: Int, removedCount: Int, lines: [Line], truncatedLineCount: Int = 0, isApproximate: Bool = false) {
        self.addedCount = addedCount
        self.removedCount = removedCount
        self.lines = lines
        self.truncatedLineCount = truncatedLineCount
        self.isApproximate = isApproximate
    }

    private static let exactDiffLineCap = 1_600

    public static func compute(
        old oldText: String?,
        new newText: String,
        maxDisplayLines: Int = 80,
        contextLines: Int = 3
    ) -> FeedDiff {
        let oldLines = splitLines(oldText)
        let newLines = splitLines(newText)

        // Trim common prefix and suffix in O(N).
        let minLen = min(oldLines.count, newLines.count)
        var prefixLen = 0
        while prefixLen < minLen && oldLines[prefixLen] == newLines[prefixLen] {
            prefixLen += 1
        }
        var suffixLen = 0
        while suffixLen < (minLen - prefixLen)
            && oldLines[oldLines.count - 1 - suffixLen] == newLines[newLines.count - 1 - suffixLen] {
            suffixLen += 1
        }

        let midOld = Array(oldLines[prefixLen ..< (oldLines.count - suffixLen)])
        let midNew = Array(newLines[prefixLen ..< (newLines.count - suffixLen)])

        if midOld.isEmpty && midNew.isEmpty {
            return FeedDiff(addedCount: 0, removedCount: 0, lines: [], truncatedLineCount: 0, isApproximate: false)
        }

        enum Op {
            case context(String)
            case removed(String)
            case added(String)
        }

        var ops: [Op] = []
        let addedCount: Int
        let removedCount: Int
        let isApproximate: Bool

        // Leading context before first difference.
        let leadContextStart = max(0, prefixLen - contextLines)
        for i in leadContextStart..<prefixLen {
            ops.append(.context(oldLines[i]))
        }

        if midOld.count + midNew.count <= exactDiffLineCap {
            isApproximate = false
            let difference = midNew.difference(from: midOld)
            var removedIndices = Set<Int>()
            var insertedIndices = Set<Int>()
            for change in difference {
                switch change {
                case .remove(let offset, _, _): removedIndices.insert(offset)
                case .insert(let offset, _, _): insertedIndices.insert(offset)
                }
            }
            removedCount = removedIndices.count
            addedCount = insertedIndices.count

            // Convert edit script to unified order while collapsing long unchanged interior runs.
            var midOps: [Op] = []
            midOps.reserveCapacity(midOld.count + midNew.count)
            var oi = 0
            var ni = 0
            while oi < midOld.count || ni < midNew.count {
                while oi < midOld.count && removedIndices.contains(oi) {
                    midOps.append(.removed(midOld[oi]))
                    oi += 1
                }
                while ni < midNew.count && insertedIndices.contains(ni) {
                    midOps.append(.added(midNew[ni]))
                    ni += 1
                }
                if oi < midOld.count && ni < midNew.count {
                    midOps.append(.context(midOld[oi]))
                    oi += 1
                    ni += 1
                }
            }

            // Collapse long interior context runs (> 2 * contextLines).
            var idx = 0
            while idx < midOps.count {
                if case .context = midOps[idx] {
                    var end = idx
                    while end < midOps.count, case .context = midOps[end] { end += 1 }
                    let runLen = end - idx
                    if runLen > contextLines * 2 + 1 {
                        ops.append(contentsOf: midOps[idx ..< (idx + contextLines)])
                        ops.append(contentsOf: midOps[(end - contextLines) ..< end])
                    } else {
                        ops.append(contentsOf: midOps[idx ..< end])
                    }
                    idx = end
                } else {
                    ops.append(midOps[idx])
                    idx += 1
                }
            }
        } else {
            isApproximate = true
            removedCount = midOld.count
            addedCount = midNew.count
            let halfCap = max(1, maxDisplayLines / 2)
            for line in midOld.prefix(halfCap) { ops.append(.removed(line)) }
            for line in midNew.prefix(halfCap) { ops.append(.added(line)) }
        }

        // Trailing context after last difference.
        let trailContextEnd = min(suffixLen, contextLines)
        let suffixStart = oldLines.count - suffixLen
        for i in 0..<trailContextEnd {
            ops.append(.context(oldLines[suffixStart + i]))
        }

        // Dedent common leading spaces across non-empty displayed lines.
        let visibleOps = Array(ops.prefix(max(1, maxDisplayLines)))
        let totalProduced = isApproximate
            ? (prefixLen > 0 ? min(prefixLen, contextLines) : 0) + midOld.count + midNew.count + trailContextEnd
            : ops.count
        let truncated = max(0, totalProduced - visibleOps.count)

        let rawTexts: [String] = visibleOps.map {
            switch $0 {
            case .context(let t), .added(let t), .removed(let t): return t
            }
        }
        let minIndent = rawTexts.compactMap { line -> Int? in
            var count = 0
            for ch in line {
                if ch == " " { count += 1 }
                else if ch == "\t" { count += 4 }
                else { return count }
            }
            return nil // blank line
        }.min() ?? 0

        let lines: [Line] = visibleOps.enumerated().map { idx, op in
            let kind: Line.Kind
            let raw: String
            switch op {
            case .context(let t): kind = .context; raw = t
            case .added(let t): kind = .added; raw = t
            case .removed(let t): kind = .removed; raw = t
            }
            return Line(id: idx, kind: kind, text: stripIndent(raw, spaces: minIndent))
        }

        return FeedDiff(
            addedCount: addedCount,
            removedCount: removedCount,
            lines: lines,
            truncatedLineCount: truncated,
            isApproximate: isApproximate
        )
    }

    private static func splitLines(_ text: String?) -> [String] {
        guard let text, !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        return normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func stripIndent(_ line: String, spaces: Int) -> String {
        guard spaces > 0, !line.isEmpty else { return line }
        var remaining = spaces
        var idx = line.startIndex
        while idx < line.endIndex && remaining > 0 {
            if line[idx] == " " {
                remaining -= 1
                idx = line.index(after: idx)
            } else if line[idx] == "\t" {
                remaining -= 4
                idx = line.index(after: idx)
            } else {
                break
            }
        }
        return String(line[idx...])
    }
}

// MARK: - Tool Output Presentation

/// Pure presentation model for a tool row's result footer and badges, keeping local vs.
/// remote path boundaries and truncation/completeness messaging directly testable.
public struct ToolOutputPresentation: Equatable, Sendable {
    public struct Action: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case openLocalFile(String)
            case openFullOutput
            case openPreviewInEditor
            case copyPath(String)
            case copyOutput
            case openRemoteVSCode(String)
        }
        public let kind: Kind
        public let label: String
        public let systemImage: String
        public let help: String
        public let accessibilityID: String
        /// True only when `.copyOutput` copies verified complete full output from local cache.
        public let copiesFullOutput: Bool

        public var isCopy: Bool {
            switch kind {
            case .copyPath, .copyOutput: return true
            default: return false
            }
        }

        public init(
            kind: Kind,
            label: String,
            systemImage: String,
            help: String,
            accessibilityID: String,
            copiesFullOutput: Bool = false
        ) {
            self.kind = kind
            self.label = label
            self.systemImage = systemImage
            self.help = help
            self.accessibilityID = accessibilityID
            self.copiesFullOutput = copiesFullOutput
        }
    }

    /// Computed once on the builder actor. Don't materialize a String for every line
    /// of a growing log, or join them again on the UI thread.
    public struct Preview: Equatable, Sendable {
        public let text: String
        public let hiddenLines: Int
        public let tail: Bool
        public let clipped: Bool

        // Count line breaks without building an array proportional to the log.
        // ICU's \R treats CRLF as one break, like Character.isNewline.
        private static let lineBreak = try! NSRegularExpression(pattern: #"\R"#)

        fileprivate init(_ output: String, tail: Bool) {
            self.tail = tail
            let range = NSRange(location: 0, length: output.utf16.count)
            let count = Self.lineBreak.numberOfMatches(in: output, range: range) + 1
            hiddenLines = count > 12 ? count - 10 : 0
            if tail {
                // Bound a single enormous line too, such as a JSON response.
                var visible = output.suffix(4096)
                var shortened = visible.startIndex != output.startIndex
                if hiddenLines > 0 {
                    let lines = visible.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    if lines.count > 10 {
                        visible = visible[lines[lines.count - 10].startIndex...]
                        shortened = false
                    }
                }
                clipped = shortened
                text = String(visible)
            } else {
                clipped = false
                if hiddenLines > 0 {
                    let head = output.split(maxSplits: 10, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    text = String(output[..<head[9].endIndex])
                } else {
                    text = output
                }
            }
        }
    }

    public let preview: Preview?
    public let trimmedOutput: String?
    public let hasOutput: Bool
    public let collapsedBadge: String?
    public let statusLabel: String?
    public let primaryAction: Action?
    public let secondaryAction: Action?

    public var showsFooter: Bool { statusLabel != nil || primaryAction != nil || secondaryAction != nil }

    public init(
        item: AgentFeedItem,
        isRemote: Bool,
        canOpenRemoteInVSCode: Bool = false,
        hasCompleteFullOutput: Bool = true
    ) {
        let trimmed = item.output.map { text in
            text.first?.isNewline == true || text.last?.isNewline == true
                ? text.trimmingCharacters(in: .newlines) : text
        }
        let nonEmptyOutput = (trimmed?.isEmpty == false) ? trimmed : nil
        self.trimmedOutput = nonEmptyOutput
        self.preview = nonEmptyOutput.map { Preview($0, tail: item.toolStatus == .inProgress || item.toolStatus == .pending) }

        let characterCount = nonEmptyOutput?.count ?? 0
        let filePath = (item.outputFile?.isEmpty == false) ? item.outputFile : nil
        let fileName = filePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "output.txt"
        let truncated = item.outputTruncated == true
        self.hasOutput = nonEmptyOutput != nil || filePath != nil

        let sizeLabel = item.outputFileBytes.map(Self.formatByteCount)
        if let filePath {
            self.collapsedBadge = sizeLabel ?? fileName
            if isRemote {
                if truncated {
                    self.statusLabel = sizeLabel.map { "Truncated · \($0) on host" } ?? "Saved on host"
                } else {
                    self.statusLabel = sizeLabel.map { "\($0) on host" } ?? "Saved on host"
                }
                if canOpenRemoteInVSCode {
                    self.primaryAction = Action(
                        kind: .openRemoteVSCode(filePath),
                        label: "Open in VS Code",
                        systemImage: "arrow.up.forward.app",
                        help: "Open \(filePath) on the remote host in VS Code",
                        accessibilityID: "tool-open-remote-vscode"
                    )
                    self.secondaryAction = Action(
                        kind: .copyPath(filePath),
                        label: "Copy path",
                        systemImage: "doc.on.doc",
                        help: "Copy remote path \(filePath)",
                        accessibilityID: "tool-copy-path"
                    )
                } else {
                    self.primaryAction = Action(
                        kind: .copyPath(filePath),
                        label: "Copy path",
                        systemImage: "doc.on.doc",
                        help: "Copy remote path \(filePath)",
                        accessibilityID: "tool-copy-path"
                    )
                    self.secondaryAction = nonEmptyOutput != nil ? Action(
                        kind: .openPreviewInEditor,
                        label: "Open preview",
                        systemImage: "arrow.up.forward.app",
                        help: "Open the synced output preview in your default editor",
                        accessibilityID: "tool-open-preview"
                    ) : nil
                }
            } else {
                if truncated {
                    self.statusLabel = sizeLabel.map { "Truncated · \($0)" } ?? "Truncated · \(fileName)"
                } else {
                    self.statusLabel = sizeLabel ?? fileName
                }
                self.primaryAction = Action(
                    kind: .openLocalFile(filePath),
                    label: "Open \(fileName)",
                    systemImage: "arrow.up.forward.app",
                    help: "Open \(filePath) in default editor",
                    accessibilityID: "tool-open-output-file"
                )
                self.secondaryAction = Action(
                    kind: .copyPath(filePath),
                    label: "Copy path",
                    systemImage: "doc.on.doc",
                    help: "Copy \(filePath)",
                    accessibilityID: "tool-copy-path"
                )
            }
        } else if truncated {
            let shown = characterCount
            if let total = item.outputTotalChars, total > shown {
                self.collapsedBadge = "truncated"
                self.statusLabel = "\(Self.formatCount(shown)) / \(Self.formatCount(total)) chars"
            } else {
                self.collapsedBadge = "truncated"
                self.statusLabel = "Output truncated"
            }
            if isRemote {
                self.primaryAction = nonEmptyOutput != nil ? Action(
                    kind: .openPreviewInEditor,
                    label: "Open preview",
                    systemImage: "arrow.up.forward.app",
                    help: "Open the synced output preview in your default editor",
                    accessibilityID: "tool-open-preview"
                ) : nil
                self.secondaryAction = nonEmptyOutput != nil ? Action(
                    kind: .copyOutput,
                    label: "Copy preview",
                    systemImage: "doc.on.doc",
                    help: "Copy output preview",
                    accessibilityID: "tool-copy-output",
                    copiesFullOutput: false
                ) : nil
            } else if hasCompleteFullOutput {
                self.primaryAction = Action(
                    kind: .openFullOutput,
                    label: "Open full output",
                    systemImage: "arrow.up.forward.app",
                    help: "Save full tool output to a temporary file and open in default editor",
                    accessibilityID: "tool-open-full-output"
                )
                self.secondaryAction = Action(
                    kind: .copyOutput,
                    label: "Copy",
                    systemImage: "doc.on.doc",
                    help: "Copy full output",
                    accessibilityID: "tool-copy-output",
                    copiesFullOutput: true
                )
            } else {
                self.primaryAction = nonEmptyOutput != nil ? Action(
                    kind: .openPreviewInEditor,
                    label: "Open preview",
                    systemImage: "arrow.up.forward.app",
                    help: "Full output is no longer cached; open the available preview in default editor",
                    accessibilityID: "tool-open-preview"
                ) : nil
                self.secondaryAction = nonEmptyOutput != nil ? Action(
                    kind: .copyOutput,
                    label: "Copy preview",
                    systemImage: "doc.on.doc",
                    help: "Copy available output preview",
                    accessibilityID: "tool-copy-output",
                    copiesFullOutput: false
                ) : nil
            }
        } else if characterCount > 600 || (preview?.hiddenLines ?? 0) > 0 {
            self.collapsedBadge = nil
            self.statusLabel = "\(Self.formatCount(characterCount)) chars"
            self.primaryAction = Action(
                kind: .openPreviewInEditor,
                label: "Open in editor",
                systemImage: "arrow.up.forward.app",
                help: "Open output in default editor",
                accessibilityID: "tool-open-editor"
            )
            self.secondaryAction = Action(
                kind: .copyOutput,
                label: "Copy",
                systemImage: "doc.on.doc",
                help: "Copy output",
                accessibilityID: "tool-copy-output",
                copiesFullOutput: false
            )
        } else {
            self.collapsedBadge = nil
            self.statusLabel = nil
            self.primaryAction = nil
            self.secondaryAction = nil
        }
    }

    public static func formatByteCount(_ bytes: Int) -> String {
        FeedFormatting.formatByteCount(bytes)
    }

    public static func formatCount(_ count: Int) -> String {
        FeedFormatting.formatCount(count)
    }
}

// MARK: - Feed Presentation Model

public struct FeedWorkRow: Equatable, Identifiable, Sendable {
    public let id: String
    public let item: AgentFeedItem
    public let isThought: Bool
    public let verb: String
    public let object: String
    public let secondary: String
    public let objectIsMonospace: Bool
    public let fullTarget: String?
    public let thoughtText: String
    public let thoughtPreview: String
    public let diff: FeedDiff?
    public let argumentsLines: [String]
    public let outputPresentation: ToolOutputPresentation
    public var outputLines: [String] {
        outputPresentation.trimmedOutput?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) ?? []
    }
    public let isFailed: Bool
    public let isInProgress: Bool
    public let isPending: Bool
    public let isCancelled: Bool
    public let firstErrorLine: String?

    public var timestamp: Date? { item.hasKnownTimestamp ? item.timestamp : nil }
    public var completion: Date? {
        if let end = item.completedAt { return end }
        guard let timestamp, let ms = item.durationMs, ms >= 0 else { return nil }
        return timestamp.addingTimeInterval(Double(ms) / 1000)
    }
    public var hasArguments: Bool { !argumentsLines.isEmpty }

    public var hasDetails: Bool {
        if isThought { return !thoughtText.isEmpty }
        return item.completedAt != nil || item.durationMs != nil || item.exitCode != nil || item.decision != nil || item.argumentBytes != nil || item.contextDelta != nil
            || diff != nil || outputPresentation.hasOutput || !argumentsLines.isEmpty || (fullTarget?.isEmpty == false)
    }
}

public struct FeedWorkGroup: Equatable, Identifiable, Sendable {
    public let id: String
    public let collapsedSummary: String
    public let expandedSummary: String
    public let failureCount: Int
    public let rows: [FeedWorkRow]
    /// Rows surfaced individually below the collapsed header (up to 3 file edits + active inProgress/pending tools).
    public let surfacedCollapsedRowIDs: [String]
    public let timestamp: Date?
    public let lastTimestamp: Date?
    public let endTimestamp: Date?
    public let endIsCompletion: Bool

    public var surfacedCollapsedRows: [FeedWorkRow] {
        let idSet = Set(surfacedCollapsedRowIDs)
        return rows.filter { idSet.contains($0.id) }
    }
}

public enum FeedBlock: Equatable, Identifiable, Sendable {
    case user(id: String, item: AgentFeedItem, presentation: UserMessagePresentation)
    case assistant(id: String, text: String, timestamp: Date?)
    case singleWork(FeedWorkRow)
    case workGroup(FeedWorkGroup)
    case background(id: String, title: String, subtitle: String?, status: AgentFeedItem.ToolStatus, timestamp: Date?)
    case compaction(id: String, label: String, timestamp: Date?)
    case status(id: String, text: String, isError: Bool, timestamp: Date?)

    public var id: String {
        switch self {
        case .user(let id, _, _): return id
        case .assistant(let id, _, _): return id
        case .singleWork(let row): return row.id
        case .workGroup(let group): return group.id
        case .background(let id, _, _, _, _): return id
        case .compaction(let id, _, _): return id
        case .status(let id, _, _, _): return id
        }
    }
}

extension FeedBlock {
    public var startTime: Date? {
        switch self {
        case .user(_, let item, _): return item.hasKnownTimestamp ? item.timestamp : nil
        case .singleWork(let row): return row.timestamp ?? row.completion
        case .workGroup(let group): return group.timestamp
        case .assistant(_, _, let date), .background(_, _, _, _, let date),
             .status(_, _, _, let date), .compaction(_, _, let date): return date
        }
    }
}

/// All visible clock text for one block, including the rows of a collapsed group.
/// The view can change disclosure state without changing the next block's reference time.
public struct FeedStamp: Equatable, Sendable {
    public fileprivate(set) var short = ""
    public fileprivate(set) var full: String?
    public fileprivate(set) var header: String?
    public fileprivate(set) var ended: String?
    public fileprivate(set) var arrow: String?
    public fileprivate(set) var arrowHelp: String?
    public fileprivate(set) var rows: [String: FeedStamp] = [:]
    public init() {}
}

/// Owned by the feed builder. Reuse these formatters across rows and streaming revisions.
public final class FeedStampFormatter {
    private let clock: Date.VerbatimFormatStyle
    private let day: Date.FormatStyle
    private let calendar: Calendar

    public init(locale: Locale = .current, timeZone: TimeZone = .current) {
        var calendar = locale.calendar
        calendar.timeZone = timeZone
        self.calendar = calendar
        clock = Date.VerbatimFormatStyle(
            format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: timeZone, calendar: calendar)
        day = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: timeZone)
    }

    public func stamps(for turns: [FeedTurn], today: Date = Date()) -> [String: FeedStamp] {
        func dated(_ date: Date) -> String {
            day.format(date) + " " + clock.format(date)
        }

        func long(_ date: Date) -> String {
            calendar.isDate(date, inSameDayAs: today) ? clock.format(date) : dated(date)
        }

        func stamp(_ date: Date?, after previous: Date?, blank: Bool) -> FeedStamp {
            var value = FeedStamp()
            guard let date else {
                if !blank { value.short = "—" }
                return value
            }
            value.short = clock.format(date)
            value.full = long(date)
            if let previous, !calendar.isDate(previous, inSameDayAs: date) {
                value.header = dated(date)
            }
            return value
        }

        var result: [String: FeedStamp] = [:]
        var previous: Date?
        for turn in turns {
            let blank = turn.blocks.allSatisfy { $0.startTime == nil }
            for block in turn.blocks {
                let date = block.startTime
                var value = stamp(date, after: previous, blank: blank)
                if blank, block.id == turn.blocks.first?.id {
                    value.header = "Time not recorded"
                } else if case .user = block, !blank {
                    value.header = value.full ?? value.short
                } else if previous == nil, date != nil {
                    value.header = value.full
                }
                switch block {
                case .singleWork(let row):
                    value.ended = row.completion.map(long)
                case .workGroup(let group):
                    if let end = group.endTimestamp {
                        value.arrow = "→ " + clock.format(end)
                        value.arrowHelp = (group.endIsCompletion ? "Last step ended " : "Last step started ") + long(end)
                    }
                    var prior = date
                    for row in group.rows {
                        let time = row.timestamp ?? row.completion
                        var child = stamp(time, after: prior, blank: blank)
                        child.ended = row.completion.map(long)
                        value.rows[row.id] = child
                        if let time { prior = time }
                    }
                default: break
                }
                result[block.id] = value
                if let date { previous = date }
            }
        }
        return result
    }
}

public struct FeedTurn: Equatable, Identifiable, Sendable {
    public let id: String
    public let blocks: [FeedBlock]
    public let isActiveTurn: Bool

    public init(id: String, blocks: [FeedBlock], isActiveTurn: Bool) {
        self.id = id
        self.blocks = blocks
        self.isActiveTurn = isActiveTurn
    }
}

public struct FeedBuildResult: Equatable, Sendable {
    public var events: [String: AgentFeedItem] = [:]
    public let turns: [FeedTurn]
    public let totalRawMatchCount: Int
    public let autoExpandedGroupIDs: Set<String>
    public let autoExpandedRowIDs: Set<String>
    /// Independent of search matches. The turn identity survives filtering and tail windowing.
    public var activeTurnID: String? = nil
    public var activeTurnGroupIDs: Set<String> = []
    public var activeTurnRowIDs: Set<String> = []
    public let hasInProgressToolInActiveTurn: Bool
    /// Number of earlier raw turns skipped during tail-windowed building (0 when full build or filtering).
    public let skippedEarlierTurnCount: Int
    /// Number of earlier rendered blocks skipped during tail-windowed building (0 when full build or filtering).
    public let skippedEarlierBlockCount: Int
    /// Number of earlier raw items skipped during tail-windowed building.
    public let skippedEarlierItemCount: Int

    /// True when any earlier turns, blocks, or raw items were omitted by tail-windowed building.
    public var hasSkippedEarlierContent: Bool {
        skippedEarlierTurnCount > 0 || skippedEarlierBlockCount > 0 || skippedEarlierItemCount > 0
    }
}

public struct FeedWindowState: Equatable, Sendable {
    public static let defaultVisibleTurns = 3
    public static let defaultMaxBlocks = 9
    public static let turnBatchStep = 3
    public static let blockBatchStep = 16

    public var visibleTurns: Int
    public var maxBlocks: Int

    public init(visibleTurns: Int = defaultVisibleTurns, maxBlocks: Int = defaultMaxBlocks) {
        self.visibleTurns = max(1, visibleTurns)
        self.maxBlocks = max(1, maxBlocks)
    }

    public mutating func loadMoreOlder() {
        visibleTurns += Self.turnBatchStep
        maxBlocks += Self.blockBatchStep
    }

    public struct SliceResult: Equatable, Sendable {
        public let turns: [FeedTurn]
        public let hasMoreOlder: Bool
        public let hiddenTurnCount: Int
        public let hiddenBlockCount: Int
    }

    /// Slices turns to the newest `visibleTurns` and caps total blocks at `maxBlocks` (bypassed when filtering).
    public func slice(_ turns: [FeedTurn], isFiltering: Bool) -> SliceResult {
        guard !isFiltering else {
            return SliceResult(turns: turns, hasMoreOlder: false, hiddenTurnCount: 0, hiddenBlockCount: 0)
        }
        let totalBlocks = turns.reduce(0) { $0 + $1.blocks.count }
        let droppedTurnsCount = max(0, turns.count - visibleTurns)
        let candidateTurns = Array(turns.suffix(visibleTurns))
        let candidateBlocks = candidateTurns.reduce(0) { $0 + $1.blocks.count }

        if candidateBlocks <= maxBlocks {
            let hiddenBlocks = totalBlocks - candidateBlocks
            return SliceResult(
                turns: candidateTurns,
                hasMoreOlder: droppedTurnsCount > 0 || hiddenBlocks > 0,
                hiddenTurnCount: droppedTurnsCount,
                hiddenBlockCount: hiddenBlocks
            )
        }

        // Keep the newest `maxBlocks` blocks across the tail turns.
        var remaining = maxBlocks
        var keptReversed: [FeedTurn] = []
        for turn in candidateTurns.reversed() {
            guard remaining > 0 else { break }
            if turn.blocks.count <= remaining {
                keptReversed.append(turn)
                remaining -= turn.blocks.count
            } else {
                let tailBlocks = Array(turn.blocks.suffix(remaining))
                keptReversed.append(FeedTurn(id: turn.id, blocks: tailBlocks, isActiveTurn: turn.isActiveTurn))
                remaining = 0
            }
        }
        let kept = Array(keptReversed.reversed())
        let keptBlockCount = kept.reduce(0) { $0 + $1.blocks.count }
        let hiddenBlocks = totalBlocks - keptBlockCount
        let hiddenTurns = max(0, turns.count - kept.count)
        return SliceResult(
            turns: kept,
            hasMoreOlder: hiddenBlocks > 0,
            hiddenTurnCount: hiddenTurns,
            hiddenBlockCount: hiddenBlocks
        )
    }
}

// MARK: - Presentation Cache & Builder

/// Caches per-item derived presentation values (diffs, cleaned user attachments, output splits)
/// across incremental streaming updates so unchanged items are never re-parsed.
public final class FeedPresentationCache {
    private struct UserKey: Equatable {
        let text: String
        let dirs: [URL]
        let isRemote: Bool
    }
    private struct DiffKey: Equatable {
        let old: String?
        let new: String
    }
    private struct RowKey: Equatable {
        let item: AgentFeedItem
        let isRemote: Bool
        let canOpenRemoteInVSCode: Bool
        let hasCompleteFullOutput: Bool
        let homeDirectory: String?
    }

    private var userCache: [String: (UserKey, UserMessagePresentation)] = [:]
    private var diffCache: [String: (DiffKey, FeedDiff)] = [:]
    private var rowCache: [String: (RowKey, FeedWorkRow)] = [:]

    public init() {}

    public func clear() {
        userCache.removeAll()
        diffCache.removeAll()
        rowCache.removeAll()
    }

    fileprivate func userPresentation(
        for item: AgentFeedItem,
        attachmentDirectories: [URL],
        isRemote: Bool
    ) -> UserMessagePresentation {
        let key = UserKey(text: item.text, dirs: attachmentDirectories, isRemote: isRemote)
        if let hit = userCache[item.id], hit.0 == key {
            return hit.1
        }
        let parsed = UserMessagePresentation.parse(
            item.text,
            attachmentDirectories: attachmentDirectories,
            isRemote: isRemote
        )
        userCache[item.id] = (key, parsed)
        return parsed
    }

    fileprivate func workRow(
        for item: AgentFeedItem,
        isRemote: Bool,
        canOpenRemoteInVSCode: Bool,
        hasCompleteFullOutput: Bool,
        homeDirectory: String?
    ) -> FeedWorkRow {
        let key = RowKey(
            item: item,
            isRemote: isRemote,
            canOpenRemoteInVSCode: canOpenRemoteInVSCode,
            hasCompleteFullOutput: hasCompleteFullOutput,
            homeDirectory: homeDirectory
        )
        if let hit = rowCache[item.id], hit.0 == key {
            return hit.1
        }

        let row: FeedWorkRow
        if item.kind == .thought {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let outPres = ToolOutputPresentation(item: item, isRemote: isRemote, canOpenRemoteInVSCode: canOpenRemoteInVSCode, hasCompleteFullOutput: false)
            row = FeedWorkRow(
                id: item.id,
                item: item,
                isThought: true,
                verb: "Thought",
                object: "",
                secondary: preview,
                objectIsMonospace: false,
                fullTarget: nil,
                thoughtText: trimmed,
                thoughtPreview: preview,
                diff: nil,
                argumentsLines: [],
                outputPresentation: outPres,
                isFailed: false,
                isInProgress: false,
                isPending: false,
                isCancelled: false,
                firstErrorLine: nil
            )
        } else {
            let parts = FeedFormatting.toolRowParts(for: item, homeDirectory: homeDirectory)
            let status = item.toolStatus ?? .completed
            let diff: FeedDiff?
            if let newText = item.diffNew {
                let dKey = DiffKey(old: item.diffOld, new: newText)
                if let hit = diffCache[item.id], hit.0 == dKey {
                    diff = hit.1
                } else {
                    let computed = FeedDiff.compute(old: item.diffOld, new: newText)
                    diffCache[item.id] = (dKey, computed)
                    diff = computed
                }
            } else {
                diff = nil
            }
            let outPres = ToolOutputPresentation(
                item: item,
                isRemote: isRemote,
                canOpenRemoteInVSCode: canOpenRemoteInVSCode,
                hasCompleteFullOutput: hasCompleteFullOutput
            )
            let argumentsLines: [String]
            if let rawArgs = item.arguments?.trimmingCharacters(in: .newlines), !rawArgs.isEmpty {
                argumentsLines = rawArgs.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            } else {
                argumentsLines = []
            }
            let firstErrorLine: String? = status == .failed
                ? outPres.trimmedOutput?.split(whereSeparator: \.isNewline)
                    .first(where: { !$0.allSatisfy(\.isWhitespace) }).map(String.init)
                : nil
            row = FeedWorkRow(
                id: item.id,
                item: item,
                isThought: false,
                verb: parts.verb,
                object: parts.object,
                secondary: parts.secondary,
                objectIsMonospace: parts.objectIsMonospace,
                fullTarget: parts.fullTarget,
                thoughtText: "",
                thoughtPreview: "",
                diff: diff,
                argumentsLines: argumentsLines,
                outputPresentation: outPres,
                isFailed: status == .failed,
                isInProgress: status == .inProgress,
                isPending: status == .pending,
                isCancelled: status == .cancelled,
                firstErrorLine: firstErrorLine
            )
        }

        rowCache[item.id] = (key, row)
        return row
    }

    /// Prunes cache entries for items no longer present in the session.
    fileprivate func prune(keeping activeIDs: Set<String>) {
        if userCache.count > activeIDs.count + 32 {
            userCache = userCache.filter { activeIDs.contains($0.key) }
        }
        if diffCache.count > activeIDs.count + 32 {
            diffCache = diffCache.filter { activeIDs.contains($0.key) }
        }
        if rowCache.count > activeIDs.count + 32 {
            rowCache = rowCache.filter { activeIDs.contains($0.key) }
        }
    }
}

public enum FeedPresentation {
    public struct Options {
        public var isActiveTurn: Bool
        public var isRemote: Bool
        public var canOpenRemoteInVSCode: Bool
        public var filterQuery: String
        public var attachmentDirectories: [URL]
        public var homeDirectory: String?
        /// When non-nil and `filterQuery` is empty, only builds the newest `maxTailTurns` turns
        /// so streaming updates on 400-item histories remain O(window) instead of O(history).
        public var maxTailTurns: Int?
        /// When non-nil and `filterQuery` is empty, stops building earlier blocks/turns once the
        /// newest `maxTailBlocks` blocks have been materialized, keeping single giant turns O(window).
        public var maxTailBlocks: Int?
        public var hasCompleteFullOutput: (AgentFeedItem) -> Bool

        public init(
            isActiveTurn: Bool = false,
            isRemote: Bool = false,
            canOpenRemoteInVSCode: Bool = false,
            filterQuery: String = "",
            attachmentDirectories: [URL] = [],
            homeDirectory: String? = nil,
            maxTailTurns: Int? = nil,
            maxTailBlocks: Int? = nil,
            hasCompleteFullOutput: @escaping (AgentFeedItem) -> Bool = { _ in true }
        ) {
            self.isActiveTurn = isActiveTurn
            self.isRemote = isRemote
            self.canOpenRemoteInVSCode = canOpenRemoteInVSCode
            self.filterQuery = filterQuery
            self.attachmentDirectories = attachmentDirectories
            self.homeDirectory = homeDirectory
            self.maxTailTurns = maxTailTurns
            self.maxTailBlocks = maxTailBlocks
            self.hasCompleteFullOutput = hasCompleteFullOutput
        }
    }

    public static func build(
        items: [AgentFeedItem],
        options: Options = Options(),
        cache: FeedPresentationCache? = nil
    ) -> FeedBuildResult {
        let localCache = cache ?? FeedPresentationCache()
        let query = options.filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isFiltering = !query.isEmpty

        func isRenderableItem(_ item: AgentFeedItem) -> Bool {
            !(item.kind == .assistant && item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        // Partition into turns: every `.user` starts a new turn.
        var rawTurns: [[AgentFeedItem]] = []
        for item in items {
            if item.kind == .user || rawTurns.isEmpty {
                rawTurns.append([item])
            } else {
                rawTurns[rawTurns.count - 1].append(item)
            }
        }
        // Drop raw turns that contain no renderable items (e.g. leading whitespace-only assistant
        // placeholders) so they neither consume `maxTailTurns` budget nor report phantom earlier content.
        rawTurns.removeAll { !$0.contains(where: isRenderableItem) }

        /// Counts rendered block units in a raw turn without allocating or running diffs/markdown.
        func blockCount(for turnItems: [AgentFeedItem]) -> Int {
            var count = 0
            var inWorkRun = false
            for item in turnItems {
                if item.kind == .tool || item.kind == .thought {
                    inWorkRun = true
                    continue
                }
                if inWorkRun {
                    count += 1
                    inWorkRun = false
                }
                if !isRenderableItem(item) {
                    continue
                }
                count += 1
            }
            if inWorkRun {
                count += 1
            }
            return count
        }

        let startTurnIndex: Int
        if !isFiltering, let limit = options.maxTailTurns, limit > 0, rawTurns.count > limit {
            startTurnIndex = rawTurns.count - limit
        } else {
            startTurnIndex = 0
        }
        var skippedEarlierTurnCount = startTurnIndex
        var skippedEarlierItemCount = startTurnIndex > 0
            ? rawTurns[0..<startTurnIndex].reduce(0) { $0 + $1.count }
            : 0
        var skippedEarlierBlockCount = startTurnIndex > 0
            ? rawTurns[0..<startTurnIndex].reduce(0) { $0 + blockCount(for: $1) }
            : 0

        // Lightweight pre-segmentation of a turn into raw block units so `maxTailBlocks` can skip
        // building (and computing Myers diffs for) off-window blocks inside giant turns.
        enum RawBlockUnit {
            case item(AgentFeedItem)
            case workRun([AgentFeedItem])
            var itemCount: Int {
                switch self {
                case .item: return 1
                case .workRun(let run): return run.count
                }
            }
        }
        func rawUnits(for turnItems: [AgentFeedItem]) -> [RawBlockUnit] {
            var units: [RawBlockUnit] = []
            var workRun: [AgentFeedItem] = []
            for item in turnItems {
                if item.kind == .tool || item.kind == .thought {
                    workRun.append(item)
                    continue
                }
                if !workRun.isEmpty {
                    units.append(.workRun(workRun))
                    workRun.removeAll(keepingCapacity: true)
                }
                if item.kind == .assistant && item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                units.append(.item(item))
            }
            if !workRun.isEmpty {
                units.append(.workRun(workRun))
            }
            return units
        }

        // Determine per-turn tail slices when `maxTailBlocks` is set (non-filtering only).
        var selectedTurnSlices: [(turnIndex: Int, turnID: String, units: ArraySlice<RawBlockUnit>, isLastTurnActive: Bool)] = []
        if !isFiltering, let blockCap = options.maxTailBlocks, blockCap > 0 {
            var remaining = blockCap
            var reversedSlices: [(turnIndex: Int, turnID: String, units: ArraySlice<RawBlockUnit>, isLastTurnActive: Bool)] = []
            var firstIncludedTurn = rawTurns.count
            for turnIndex in stride(from: rawTurns.count - 1, through: startTurnIndex, by: -1) {
                guard remaining > 0 else {
                    skippedEarlierTurnCount += 1
                    skippedEarlierItemCount += rawTurns[turnIndex].count
                    skippedEarlierBlockCount += blockCount(for: rawTurns[turnIndex])
                    continue
                }
                let turnItems = rawTurns[turnIndex]
                let units = rawUnits(for: turnItems)
                guard !units.isEmpty else { continue }
                firstIncludedTurn = turnIndex
                let isLastTurnActive = options.isActiveTurn && turnIndex == rawTurns.count - 1
                let turnID = "turn:" + (turnItems.first?.id ?? "\(turnIndex)")
                if units.count <= remaining {
                    reversedSlices.append((turnIndex, turnID, units[...], isLastTurnActive))
                    remaining -= units.count
                } else {
                    let dropCount = units.count - remaining
                    skippedEarlierBlockCount += dropCount
                    for dropped in units[0..<dropCount] {
                        skippedEarlierItemCount += dropped.itemCount
                    }
                    reversedSlices.append((turnIndex, turnID, units[dropCount...], isLastTurnActive))
                    remaining = 0
                }
            }
            _ = firstIncludedTurn
            selectedTurnSlices = reversedSlices.reversed()
        } else {
            selectedTurnSlices.reserveCapacity(rawTurns.count - startTurnIndex)
            for turnIndex in startTurnIndex..<rawTurns.count {
                let turnItems = rawTurns[turnIndex]
                let units = rawUnits(for: turnItems)
                let isLastTurnActive = options.isActiveTurn && turnIndex == rawTurns.count - 1
                let turnID = "turn:" + (turnItems.first?.id ?? "\(turnIndex)")
                selectedTurnSlices.append((turnIndex, turnID, units[...], isLastTurnActive))
            }
        }

        var events: [String: AgentFeedItem] = [:]
        var turns: [FeedTurn] = []
        var totalRawMatches = 0
        var autoExpandedGroups = Set<String>()
        var autoExpandedRows = Set<String>()
        let activeTurn = options.isActiveTurn ? rawTurns.last : nil
        let hasInProgressToolInActiveTurn = activeTurn?.contains {
            $0.kind == .tool && ($0.toolStatus == .inProgress || $0.toolStatus == .pending)
        } ?? false
        var activeTurnGroups = Set<String>()
        var activeTurnRows = Set<String>()

        for slice in selectedTurnSlices {
            let isLastTurnActive = slice.isLastTurnActive
            var blocks: [FeedBlock] = []
            blocks.reserveCapacity(slice.units.count)

            func buildWorkRun(_ runItems: [AgentFeedItem], isTailOfActiveTurn: Bool) {
                guard !runItems.isEmpty else { return }

                let builtRows: [FeedWorkRow] = runItems.map { item in
                    localCache.workRow(
                        for: item,
                        isRemote: options.isRemote,
                        canOpenRemoteInVSCode: options.canOpenRemoteInVSCode,
                        hasCompleteFullOutput: options.hasCompleteFullOutput(item),
                        homeDirectory: options.homeDirectory
                    )
                }

                let activeLiveRows: [FeedWorkRow] = isTailOfActiveTurn
                    ? builtRows.filter { !$0.isThought && ($0.isInProgress || $0.isPending) }
                    : []
                let groupID = "group:" + runItems[0].id
                if isLastTurnActive {
                    for row in builtRows where !row.isThought && row.hasDetails {
                        activeTurnRows.insert(row.id)
                    }
                    if builtRows.count > 1 && builtRows.contains(where: { !$0.isThought }) {
                        activeTurnGroups.insert(groupID)
                    }
                }

                let matchingRows: [FeedWorkRow]
                if isFiltering {
                    matchingRows = builtRows.filter { row in
                        matches(row.item, query: query, userPresentation: nil)
                    }
                    totalRawMatches += matchingRows.count
                    guard !matchingRows.isEmpty else { return }
                } else {
                    matchingRows = builtRows
                }

                if runItems.count == 1, let single = matchingRows.first {
                    if isFiltering && matchNeedsRowExpansion(single, query: query) {
                        autoExpandedRows.insert(single.id)
                    }
                    blocks.append(.singleWork(single))
                    return
                }

                let editRows = builtRows.filter { !$0.isThought && $0.diff != nil }
                let surfaceEdits = editRows.count > 0 && editRows.count <= 3

                var surfacedIDs: [String] = []
                var surfacedSeen = Set<String>()
                if surfaceEdits {
                    for r in editRows where surfacedSeen.insert(r.id).inserted {
                        surfacedIDs.append(r.id)
                    }
                }
                for r in activeLiveRows where surfacedSeen.insert(r.id).inserted {
                    surfacedIDs.append(r.id)
                }

                let failureCount = builtRows.filter(\.isFailed).count
                let collapsedSummary = groupSummary(builtRows, excludeEdits: surfaceEdits)
                let expandedSummary = groupSummary(builtRows, excludeEdits: false)

                if isFiltering {
                    autoExpandedGroups.insert(groupID)
                    for r in matchingRows where matchNeedsRowExpansion(r, query: query) {
                        autoExpandedRows.insert(r.id)
                    }
                }

                let groupRows = isFiltering ? matchingRows : builtRows
                let knownTimestamps = groupRows.compactMap(\.timestamp)
                let running = groupRows.contains { $0.isInProgress || $0.isPending }
                    || (isTailOfActiveTurn && groupRows.last?.isThought == true)
                let last = running ? nil : groupRows.last
                blocks.append(.workGroup(FeedWorkGroup(
                    id: groupID,
                    collapsedSummary: collapsedSummary,
                    expandedSummary: expandedSummary,
                    failureCount: failureCount,
                    rows: groupRows,
                    surfacedCollapsedRowIDs: surfacedIDs,
                    timestamp: groupRows.compactMap { $0.timestamp ?? $0.completion }.min(),
                    lastTimestamp: knownTimestamps.max(),
                    endTimestamp: last?.completion ?? last?.timestamp,
                    endIsCompletion: last?.completion != nil
                )))
            }

            let lastUnitIdx = slice.units.indices.last
            for unitIdx in slice.units.indices {
                switch slice.units[unitIdx] {
                case .workRun(let runItems):
                    buildWorkRun(runItems, isTailOfActiveTurn: isLastTurnActive && unitIdx == lastUnitIdx)

                case .item(let item):
                    switch item.kind {
                    case .user:
                        let pres = localCache.userPresentation(
                            for: item,
                            attachmentDirectories: options.attachmentDirectories,
                            isRemote: options.isRemote
                        )
                        if isFiltering {
                            guard matches(item, query: query, userPresentation: pres) else { continue }
                            totalRawMatches += 1
                        }
                        blocks.append(.user(id: item.id, item: item, presentation: pres))

                    case .assistant:
                        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }
                        if isFiltering {
                            guard matches(item, query: query, userPresentation: nil) else { continue }
                            totalRawMatches += 1
                        }
                        blocks.append(.assistant(
                            id: item.id,
                            text: trimmed,
                            timestamp: item.hasKnownTimestamp ? item.timestamp : nil
                        ))

                    case .background:
                        if isFiltering {
                            guard matches(item, query: query, userPresentation: nil) else { continue }
                            totalRawMatches += 1
                        }
                        blocks.append(.background(
                            id: item.id,
                            title: item.title ?? item.text,
                            subtitle: item.subtitle,
                            status: item.toolStatus ?? .inProgress,
                            timestamp: item.hasKnownTimestamp ? item.timestamp : nil
                        ))

                    case .compaction:
                        if isFiltering {
                            guard matches(item, query: query, userPresentation: nil) else { continue }
                            totalRawMatches += 1
                        }
                        let label = [item.title ?? "Context compacted", item.subtitle, item.compactionReason]
                            .compactMap { s -> String? in
                                guard let s, !s.isEmpty else { return nil }
                                return s
                            }
                            .joined(separator: " · ")
                        if item.hasSummary == true { events[item.id] = item }
                        blocks.append(.compaction(
                            id: item.id,
                            label: label.isEmpty ? item.text : label,
                            timestamp: item.hasKnownTimestamp ? item.timestamp : nil
                        ))

                    case .status:
                        if isFiltering {
                            guard matches(item, query: query, userPresentation: nil) else { continue }
                            totalRawMatches += 1
                        }
                        if item.receipt != nil || item.cacheDrop != nil { events[item.id] = item }
                        blocks.append(.status(
                            id: item.id,
                            text: item.text,
                            isError: item.title == "Error",
                            timestamp: item.hasKnownTimestamp ? item.timestamp : nil
                        ))

                    case .tool, .thought:
                        break
                    }
                }
            }

            if !blocks.isEmpty {
                turns.append(FeedTurn(id: slice.turnID, blocks: blocks, isActiveTurn: isLastTurnActive))
            }
        }

        if cache != nil && skippedEarlierTurnCount == 0 && skippedEarlierBlockCount == 0 && skippedEarlierItemCount == 0 {
            localCache.prune(keeping: Set(items.map(\.id)))
        }

        return FeedBuildResult(
            events: events,
            turns: turns,
            totalRawMatchCount: isFiltering ? totalRawMatches : items.count,
            autoExpandedGroupIDs: autoExpandedGroups,
            autoExpandedRowIDs: autoExpandedRows,
            activeTurnID: activeTurn?.first.map { "turn:" + $0.id },
            activeTurnGroupIDs: activeTurnGroups,
            activeTurnRowIDs: activeTurnRows,
            hasInProgressToolInActiveTurn: hasInProgressToolInActiveTurn,
            skippedEarlierTurnCount: skippedEarlierTurnCount,
            skippedEarlierBlockCount: skippedEarlierBlockCount,
            skippedEarlierItemCount: skippedEarlierItemCount
        )
    }

    /// Generates the concise group summary such as "Read 7 files, called 2 tools" or "Thought".
    public static func groupSummary(_ rows: [FeedWorkRow], excludeEdits: Bool) -> String {
        var reads = 0
        var edits = 0
        var commands = 0
        var calls = 0
        var hasThought = false

        for row in rows {
            if row.isThought {
                hasThought = true
                continue
            }
            let name = row.item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = row.item.title ?? ""
            if name == "read_file" || title.hasPrefix("Read ") {
                reads += 1
            } else if name == "edit_file" || name == "write_file" || row.diff != nil || title.hasPrefix("Edit ") || title.hasPrefix("Write ") {
                if !excludeEdits { edits += 1 }
            } else if name == "run_command" {
                commands += 1
            } else {
                calls += 1
            }
        }

        var parts: [String] = []
        func add(_ count: Int, _ verb: String, _ noun: String) {
            guard count > 0 else { return }
            parts.append("\(verb) \(count) \(noun)\(count == 1 ? "" : "s")")
        }
        add(reads, "read", "file")
        add(edits, "edited", "file")
        add(commands, "ran", "command")
        add(calls, "called", "tool")

        if parts.isEmpty {
            return hasThought ? "Thought" : ""
        }
        let joined = parts.joined(separator: ", ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }

    private static func matches(_ item: AgentFeedItem, query: String, userPresentation: UserMessagePresentation?) -> Bool {
        if item.text.lowercased().contains(query) { return true }
        if let t = item.title, t.lowercased().contains(query) { return true }
        if let s = item.subtitle, s.lowercased().contains(query) { return true }
        if let o = item.output, o.lowercased().contains(query) { return true }
        if let a = item.arguments, a.lowercased().contains(query) { return true }
        if let f = item.outputFile, f.lowercased().contains(query) { return true }
        if let d = item.diffPath, d.lowercased().contains(query) { return true }
        if let u = userPresentation {
            if u.cleanedText.lowercased().contains(query) { return true }
            if u.attachments.contains(where: { $0.displayName.lowercased().contains(query) }) { return true }
        }
        return false
    }

    private static func matchNeedsRowExpansion(_ row: FeedWorkRow, query: String) -> Bool {
        if row.isThought {
            return !row.thoughtPreview.lowercased().contains(query)
        }
        let visibleSecondary = (row.isFailed ? row.firstErrorLine : nil) ?? row.secondary
        let visibleHeaderMatches = row.verb.lowercased().contains(query)
            || row.object.lowercased().contains(query)
            || visibleSecondary.lowercased().contains(query)
        return !visibleHeaderMatches
    }
}
