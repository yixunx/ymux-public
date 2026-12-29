import Foundation
import YmuxProtocol

/// A presentation window over durable history. Deletion keeps ledger cursors and
/// action provenance intact, but removed entries never occupy Discussion space.
public struct GoalDiscussion {
    /// A current action and the live entry that last posted it. `sourceID` is nil
    /// when that entry was deleted or no longer exists.
    public struct OpenAction: Equatable {
        public let action: String
        public let sourceID: String?
    }

    public let leading: [GoalLedgerEntry]
    /// Entries around `focus`, when it would otherwise be hidden (#237).
    public let focused: [GoalLedgerEntry]
    public let trailing: [GoalLedgerEntry]
    /// Hidden between the opening entry and `focused`.
    public let hiddenBeforeFocus: Int
    /// Hidden just above `trailing`; these are what "Show earlier" reveals.
    public let hiddenCount: Int
    public let entryCount: Int
    public let lastAuthorID: String?
    public let openActions: [OpenAction]
    private let entries: [GoalLedgerEntry]
    private let recentCount: Int

    /// All entries rendered on screen, in order (opening, focused, trailing).
    public var visibleEntries: [GoalLedgerEntry] {
        var result: [GoalLedgerEntry] = []
        result.reserveCapacity(leading.count + focused.count + trailing.count)
        result.append(contentsOf: leading)
        result.append(contentsOf: focused)
        result.append(contentsOf: trailing)
        return result
    }

    /// How many entries show on each side of `focus`.
    public static let focusContext = 2

    public init(entries: [GoalLedgerEntry], openActions: [String], expandedCount: Int = 0, focus: String? = nil,
                recentCount: Int = 10, keepsOpeningEntry: Bool = true, retainingHistoryForReplies: Set<String> = []) {
        self.entries = entries
        var liveIndices: [Int] = []
        liveIndices.reserveCapacity(entries.count)
        var arrived = 0
        var focusLiveIndex: Int?
        for i in entries.indices where entries[i].deletedAt == nil {
            let livePos = liveIndices.count
            liveIndices.append(i)
            if !retainingHistoryForReplies.isEmpty, retainingHistoryForReplies.contains(entries[i].id) {
                arrived += 1
            }
            if let focus, focusLiveIndex == nil, entries[i].id == focus {
                focusLiveIndex = livePos
            }
        }
        entryCount = liveIndices.count
        lastAuthorID = liveIndices.last.map { entries[$0].authorID }
        // A goal keeps its opening entry; a session discussion has a separate opening card.
        // A reply made from this window gets an extra slot once it arrives. Evicting
        // an older post can move the request even when the viewport is at y=0.
        self.recentCount = max(1, recentCount) + arrived
        let trailingCount = self.recentCount + max(0, expandedCount)
        let openingCount = min(liveIndices.count, keepsOpeningEntry ? 1 : 0)
        let hiddenEnd = max(openingCount, liveIndices.count - trailingCount)
        let hidden = openingCount..<hiddenEnd
        if hidden.isEmpty {
            leading = liveIndices.map { entries[$0] }
            trailing = []
        } else {
            leading = liveIndices[0..<openingCount].map { entries[$0] }
            trailing = liveIndices[hiddenEnd..<liveIndices.count].map { entries[$0] }
        }
        if !hidden.isEmpty, let index = focusLiveIndex, hidden.contains(index) {
            let lower = max(hidden.lowerBound, index - Self.focusContext)
            let upper = min(hidden.upperBound, index + Self.focusContext + 1)
            focused = liveIndices[lower..<upper].map { entries[$0] }
            hiddenBeforeFocus = lower - hidden.lowerBound
            hiddenCount = hidden.upperBound - upper
        } else { focused = []; hiddenBeforeFocus = 0; hiddenCount = hidden.count }
        // Use the latest occurrence including tombstones, so deleting a newer
        // action post never makes an older, superseded occurrence current again.
        if openActions.isEmpty {
            self.openActions = []
        } else {
            self.openActions = openActions.map { action in
                let source = entries.last { $0.actions.contains(action) }
                return OpenAction(action: action, sourceID: source?.deletedAt == nil ? source?.id : nil)
            }
        }
    }

    /// Whether the entry is currently rendered rather than collapsed.
    public func isVisible(_ entryID: String) -> Bool {
        leading.contains { $0.id == entryID } || focused.contains { $0.id == entryID } || trailing.contains { $0.id == entryID }
    }

    /// The smallest expansion at least `current` that renders a live entry, or
    /// nil when the entry is deleted or absent.
    public func expandedCount(revealing entryID: String, current: Int) -> Int? {
        var liveIndex = 0
        for i in entries.indices where entries[i].deletedAt == nil {
            if entries[i].id == entryID {
                return isVisible(entryID) ? current : max(current, entryCount - liveIndex - recentCount)
            }
            liveIndex += 1
        }
        return nil
    }
}

/// Finds discussion entries without rendering them (#237). Rendering a whole long
/// discussion so that the page could search it took minutes and gigabytes.
public enum DiscussionSearch {
    /// The IDs of live entries containing `query`, oldest first, ignoring case and the
    /// `*` and `` ` `` of Markdown emphasis, which the rendered page doesn't show.
    public static func matches(_ entries: [GoalLedgerEntry], query: String, isCancelled: () -> Bool = { false }) -> [String] {
        guard !query.isEmpty else { return [] }
        let needle = Needle(query)
        var found: [String] = []
        for (index, entry) in entries.enumerated() where entry.deletedAt == nil {
            if index % 256 == 0, isCancelled() { return [] }
            if needle.isInBody(entry) || needle.isIn(entry.author) || (entry.quotedAction.map(needle.isIn) ?? false) || entry.actions.contains(where: needle.isIn) { found.append(entry.id) }
        }
        return found
    }

    /// Where a search found its words: the match with a little text on each side, on one line.
    public struct Excerpt: Equatable, Sendable {
        public var before: String, match: String, after: String
        public init(before: String, match: String, after: String) { self.before = before; self.match = match; self.after = after }
        public var text: String { before + match + after }
    }
    /// A query for text that isn't in a discussion now (#479), with the same rules.
    struct TextQuery {
        private let needle: Needle
        init(_ query: String) { needle = Needle(query) }
        func isIn(_ text: String) -> Bool { needle.isIn(text) }
        /// Whether a message's UTF-8 can contain it. The words may still be in an app's block,
        /// which isn't the discussion's text; `excerpt` tells.
        func mayBeIn(_ text: UnsafeBufferPointer<UInt8>) -> Bool { needle.isIn(text) }
        /// Nil when it isn't in the text a discussion shows for `body`.
        func excerpt(in body: String, before: Int = 32, after: Int = 160) -> Excerpt? {
            for case .markdown(let text) in InlineApp.segments(body) {
                // `Needle` skips these inside a match, so they go before looking for its place.
                let plain = needle.skipsMarkup ? String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 != "*" && $0 != "`" })) : text
                guard let range = plain.range(of: needle.query, options: .caseInsensitive) else { continue }
                func line(_ part: Substring) -> String { part.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
                let head = plain[..<range.lowerBound], tail = plain[range.upperBound...]
                let start = head.suffix(before), end = tail.prefix(after)
                return Excerpt(before: (start.count < head.count ? "…" : "") + line(start) + (start.last?.isWhitespace == true && !line(start).isEmpty ? " " : ""),
                               match: line(plain[range]),
                               after: (end.first?.isWhitespace == true && !line(end).isEmpty ? " " : "") + line(end) + (end.count < tail.count ? "…" : ""))
            }
            return nil
        }
    }

    /// A long discussion is tens of megabytes, and Foundation's case-insensitive search
    /// took seconds over it. A query whose only cased characters are ASCII (English,
    /// Chinese, Japanese…) scans the UTF-8 bytes directly: ASCII case folding can't
    /// misread a multi-byte character, whose bytes are all above 127. Any other query,
    /// such as "É", uses Foundation.
    private struct Needle {
        let query: String
        let bytes: [UInt8]?
        /// Markup the page doesn't show is skipped, unless the query itself contains it.
        let skipsMarkup: Bool
        init(_ query: String) {
            self.query = query
            let utf8 = Array(query.utf8)
            let onlyASCIICase = query.unicodeScalars.allSatisfy { $0.isASCII || ($0.properties.lowercaseMapping == String($0) && $0.properties.uppercaseMapping == String($0)) }
            bytes = onlyASCIICase ? utf8.map(Self.folded) : nil
            skipsMarkup = !utf8.contains { $0 == 42 || $0 == 96 }
        }
        func isInBody(_ entry: GoalLedgerEntry) -> Bool {
            guard InlineApp.entryShowsApps(authorID: entry.authorID, kind: entry.kind),
                  InlineApp.mayContainBlock(entry.body) else { return isIn(entry.body) }
            // App paths, titles and snapshot metadata never appear as discussion text.
            return InlineApp.segments(entry.body).contains {
                if case .markdown(let text) = $0 { return isIn(text) }
                return false
            }
        }
        func isIn(_ text: UnsafeBufferPointer<UInt8>) -> Bool {
            guard let bytes else { return slowlyIn(String(decoding: text, as: UTF8.self)) }
            return Self.scan(text, for: bytes, skipsMarkup: skipsMarkup)
        }
        private static func folded(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }
        func isIn(_ text: String) -> Bool {
            guard let bytes else { return slowlyIn(text) }
            var copy = text
            return copy.withUTF8 { Self.scan($0, for: bytes, skipsMarkup: skipsMarkup) }
        }
        private static func scan(_ text: UnsafeBufferPointer<UInt8>, for needle: [UInt8], skipsMarkup: Bool) -> Bool {
            let first = needle[0], count = text.count
            var start = 0
            while start < count {
                guard folded(text[start]) == first else { start += 1; continue }
                var at = start + 1, matched = 1
                while matched < needle.count, at < count {
                    let byte = text[at]
                    if skipsMarkup, byte == 42 || byte == 96 { at += 1; continue }
                    guard folded(byte) == needle[matched] else { break }
                    at += 1; matched += 1
                }
                if matched == needle.count { return true }
                start += 1
            }
            return false
        }
        private func slowlyIn(_ text: String) -> Bool {
            if text.range(of: query, options: .caseInsensitive) != nil { return true }
            guard skipsMarkup, text.utf8.contains(where: { $0 == 42 || $0 == 96 }) else { return false }
            let plain = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 != "*" && $0 != "`" }))
            return plain.range(of: query, options: .caseInsensitive) != nil
        }
    }
}
