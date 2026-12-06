import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The diff a guided review is built on (#188). ymux runs git itself and cuts
/// the result into numbered change units, one per contiguous run of changed
/// lines (a `-U0` hunk). Agents only assign units to steps, so a guide can't
/// misquote or leave out code.
///
/// Renamed, copied and binary files, mode-only changes, empty files and files
/// with more than `wholeFileLineLimit` changed lines are one unit for the whole
/// file, which a guide can only assign whole.
public struct ReviewDiff: Equatable, Sendable {
    public var files: [ReviewDiffFile]
    public var units: [ReviewUnit]
    public init(files: [ReviewDiffFile] = [], units: [ReviewUnit] = []) { self.files = files; self.units = units }

    public static let wholeFileLineLimit = 2000

    public var addedCount: Int { files.reduce(0) { $0 + $1.addedCount } }
    public var removedCount: Int { files.reduce(0) { $0 + $1.removedCount } }
    public var isEmpty: Bool { files.isEmpty }
    public func unit(_ number: Int) -> ReviewUnit? { number >= 1 && number <= units.count ? units[number - 1] : nil }
    public func unit(key: String) -> ReviewUnit? { units.first { $0.key == key } }

    /// The removed lines, then the added lines, of a unit, numbered from 1 as
    /// guides and `ymux_review_diff` count them.
    public func lines(of unit: ReviewUnit) -> [(removed: Bool, text: String)] {
        let file = files[unit.file]
        let hunks = unit.hunk.map { [file.hunks[$0]] } ?? file.hunks
        return hunks.flatMap { hunk in hunk.removed.map { (true, $0) } + hunk.added.map { (false, $0) } }
    }

    /// Parses `git diff --no-color --full-index -U0 --inter-hunk-context=0` output.
    ///
    /// Lines are split at LF bytes, so a CR that belongs to a file's content stays
    /// in it (#188 review F1). Each hunk must contain exactly the old and new line
    /// counts its header gives; output that ends inside a hunk, or has an
    /// unexpected line after one, throws rather than yielding a partial diff. A
    /// hunk with unchanged lines inside it (from `diff.interHunkContext` or a
    /// similar setting) is cut into one hunk per run of changes (F2).
    public static func parse(_ text: String, wholeFileLineLimit: Int = wholeFileLineLimit) throws -> ReviewDiff {
        var files: [ReviewDiffFile] = []
        var current: ReviewDiffFile?
        var open: OpenHunk?
        func fail(_ detail: String) -> YmuxError { YmuxError.message("ymux couldn't read git's diff output (\(detail)); nothing is shown rather than part of the change.") }
        func closeHunk() {
            guard let hunk = open else { return }
            current?.hunks += hunk.runs()
            open = nil
        }
        func flushFile() {
            closeHunk()
            if let file = current { files.append(file) }
            current = nil
        }
        let header = try! NSRegularExpression(pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#)
        let lines = Data(text.utf8).split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        for (index, line) in lines.enumerated() {
            if var hunk = open {
                if !hunk.complete {
                    // Markers are single ASCII bytes; a Character would join one with a
                    // combining mark at the start of the line's content (review R1).
                    guard let first = line.utf8.first, [UInt8(ascii: "-"), UInt8(ascii: "+"), UInt8(ascii: " "), UInt8(ascii: "\\")].contains(first) else {
                        throw fail("a hunk of \(current?.path ?? "a file") ends after \(hunk.oldSeen) of \(hunk.oldCount) old and \(hunk.newSeen) of \(hunk.newCount) new lines")
                    }
                    hunk.add(line); open = hunk; continue
                }
                if line.utf8.first == UInt8(ascii: "\\") { hunk.add(line); open = hunk; continue }
                closeHunk()
                if !(line.hasPrefix("diff --git ") || line.hasPrefix("@@ ") || (line.isEmpty && index == lines.count - 1)) {
                    throw fail("unexpected line after a hunk of \(current?.path ?? "a file"): \(line.prefix(80))")
                }
            }
            if line.hasPrefix("diff --git ") {
                flushFile()
                current = ReviewDiffFile(path: Self.headerPath(String(line.dropFirst(11))) ?? "")
                continue
            }
            guard current != nil else { continue }
            let ns = line as NSString
            if let match = header.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                func number(_ i: Int, _ fallback: Int) -> Int { match.range(at: i).location == NSNotFound ? fallback : Int(ns.substring(with: match.range(at: i))) ?? fallback }
                open = OpenHunk(oldStart: number(1, 0), oldCount: number(2, 1), newStart: number(3, 0), newCount: number(4, 1))
                continue
            }
            if current?.hunks.isEmpty == false, !line.isEmpty { throw fail("unexpected line in \(current?.path ?? "a file"): \(line.prefix(80))") }
            if line.hasPrefix("--- ") {
                let path = String(line.dropFirst(4))
                if path == "/dev/null" { current?.status = .added } else if let p = Self.prefixed(path, "a/"), current?.oldPath == nil { current?.oldPath = p }
            } else if line.hasPrefix("+++ ") {
                let path = String(line.dropFirst(4))
                if path == "/dev/null" { current?.status = .deleted } else if let p = Self.prefixed(path, "b/") { current?.path = p }
            } else if line.hasPrefix("rename from ") { current?.oldPath = Self.unquote(String(line.dropFirst(12))); current?.status = .renamed }
            else if line.hasPrefix("rename to ") { current?.path = Self.unquote(String(line.dropFirst(10))); current?.status = .renamed }
            else if line.hasPrefix("copy from ") { current?.oldPath = Self.unquote(String(line.dropFirst(10))); current?.status = .copied }
            else if line.hasPrefix("copy to ") { current?.path = Self.unquote(String(line.dropFirst(8))); current?.status = .copied }
            else if line.hasPrefix("new file mode ") { current?.status = .added; current?.newMode = String(line.dropFirst(14)) }
            else if line.hasPrefix("deleted file mode ") { current?.status = .deleted; current?.oldMode = String(line.dropFirst(18)) }
            else if line.hasPrefix("old mode ") { current?.oldMode = String(line.dropFirst(9)) }
            else if line.hasPrefix("new mode ") { current?.newMode = String(line.dropFirst(9)) }
            else if line.hasPrefix("index ") {
                let parts = line.dropFirst(6).split(separator: " ")
                let blobs = parts.first?.components(separatedBy: "..") ?? []
                if blobs.count == 2 { current?.oldBlob = blobs[0]; current?.newBlob = blobs[1] }
                if parts.count > 1 {
                    if current?.oldMode == nil { current?.oldMode = String(parts[1]) }
                    if current?.newMode == nil { current?.newMode = String(parts[1]) }
                }
            } else if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") { current?.binary = true }
        }
        if let hunk = open, !hunk.complete { throw fail("the output ends inside a hunk of \(current?.path ?? "a file")") }
        flushFile()
        return number(files, wholeFileLineLimit: wholeFileLineLimit)
    }

    /// A hunk being read: its body lines, counted against the header.
    struct OpenHunk {
        var oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
        var body: [(kind: Character, text: String)] = []
        var oldSeen = 0, newSeen = 0
        var missing: [Int] = [] // indexes of body lines followed by "\ No newline at end of file"
        var complete: Bool { oldSeen == oldCount && newSeen == newCount }
        mutating func add(_ line: String) {
            guard let byte = line.utf8.first else { return }
            let kind = Character(UnicodeScalar(byte))
            if kind == "\\" { if !body.isEmpty { missing.append(body.count - 1) }; return }
            body.append((kind, String(decoding: line.utf8.dropFirst(), as: UTF8.self)))
            if kind != "+" { oldSeen += 1 }
            if kind != "-" { newSeen += 1 }
        }
        /// One hunk per contiguous run of changed lines, with git's line-number conventions.
        func runs() -> [ReviewHunk] {
            var result: [ReviewHunk] = []
            var old = oldCount > 0 ? oldStart : oldStart + 1, new = newCount > 0 ? newStart : newStart + 1
            var run: ReviewHunk?
            var firstOld = 0, firstNew = 0
            func finish() {
                guard var hunk = run else { return }
                hunk.oldStart = hunk.removed.isEmpty ? old - 1 : firstOld
                hunk.newStart = hunk.added.isEmpty ? new - 1 : firstNew
                hunk.oldCount = hunk.removed.count; hunk.newCount = hunk.added.count
                result.append(hunk); run = nil
            }
            for (i, line) in body.enumerated() {
                switch line.kind {
                case "-":
                    if let current = run, !current.added.isEmpty { _ = current; finish() }
                    if run == nil { run = ReviewHunk(oldStart: 0, oldCount: 0, newStart: 0, newCount: 0) }
                    if run!.removed.isEmpty { firstOld = old }
                    run!.removed.append(line.text)
                    if missing.contains(i) { run!.oldMissingNewline = true }
                    old += 1
                case "+":
                    if run == nil { run = ReviewHunk(oldStart: 0, oldCount: 0, newStart: 0, newCount: 0) }
                    if run!.added.isEmpty { firstNew = new }
                    run!.added.append(line.text)
                    if missing.contains(i) { run!.newMissingNewline = true }
                    new += 1
                default:
                    finish()
                    old += 1; new += 1
                }
            }
            finish()
            return result
        }
    }

    /// Assigns unit numbers and identity keys in diff order.
    static func number(_ parsed: [ReviewDiffFile], wholeFileLineLimit: Int) -> ReviewDiff {
        var files = parsed, units: [ReviewUnit] = [], seen: [String: Int] = [:]
        func add(_ base: String, file: Int, hunk: Int?, lineCount: Int, reason: String?) -> Int {
            let n = (seen[base] ?? 0) + 1; seen[base] = n
            units.append(ReviewUnit(number: units.count + 1, key: n == 1 ? base : base + "#\(n)", file: file, hunk: hunk, lineCount: lineCount, wholeReason: reason))
            return units.count
        }
        for i in files.indices {
            let file = files[i]
            let reason = file.wholeFileReason(limit: wholeFileLineLimit)
            files[i].wholeReason = reason
            if let reason {
                let fields = [file.status.rawValue, file.oldPath ?? "", file.path, file.oldMode ?? "", file.newMode ?? "", file.oldBlob ?? "", file.newBlob ?? "",
                              file.blobsKnown ? "" : file.hunks.map(Self.hunkFingerprint).joined(separator: "\u{2}")]
                let number = add("F:" + file.path + ":" + Self.hash(fields.joined(separator: "\u{1}")), file: i, hunk: nil, lineCount: file.addedCount + file.removedCount, reason: reason)
                files[i].units = [number]
                files[i].hunkUnits = Array(repeating: number, count: file.hunks.count)
            } else {
                // Numbered afresh (uncommitted changes number git's parsed files a second time).
                files[i].units = []; files[i].hunkUnits = []
                for (h, hunk) in file.hunks.enumerated() {
                    let number = add("L:" + file.path + ":" + Self.hash(Self.hunkFingerprint(hunk)), file: i, hunk: h, lineCount: hunk.removed.count + hunk.added.count, reason: nil)
                    files[i].units.append(number); files[i].hunkUnits.append(number)
                }
            }
        }
        return ReviewDiff(files: files, units: units)
    }

    static func hunkFingerprint(_ hunk: ReviewHunk) -> String {
        hunk.removed.joined(separator: "\n") + "\u{1}" + hunk.added.joined(separator: "\n") + "\u{1}" + (hunk.oldMissingNewline ? "o" : "") + (hunk.newMissingNewline ? "n" : "")
    }
    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }

    /// A `---`/`+++` header's path. git ends an unquoted name that contains a
    /// space with a tab separator (F5); a name that really ends in a tab is quoted.
    static func prefixed(_ path: String, _ prefix: String) -> String? {
        let path = path.utf8.first == UInt8(ascii: "\"") ? unquote(path) : path.utf8.last == UInt8(ascii: "\t") ? String(decoding: path.utf8.dropLast(), as: UTF8.self) : path
        return dropBytes(prefix, from: path)
    }
    /// `text` without `prefix`, compared as bytes: a name may start with a
    /// combining mark, which a Character comparison would join to the "/".
    static func dropBytes(_ prefix: String, from text: String) -> String? {
        text.utf8.starts(with: prefix.utf8) ? String(decoding: text.utf8.dropFirst(prefix.utf8.count), as: UTF8.self) : nil
    }
    /// The path in `a/P b/P` (both sides equal, as in a header without ---/+++ lines).
    static func headerPath(_ text: String) -> String? {
        if text.utf8.first == UInt8(ascii: "\"") {
            var rest = Substring(text)
            guard let first = quotedToken(&rest) else { return nil }
            return dropBytes("a/", from: first) ?? first
        }
        let bytes = Array(text.utf8), count = bytes.count
        guard bytes.starts(with: Array("a/".utf8)), count >= 7, (count - 5) % 2 == 0 else { return nil }
        let length = (count - 5) / 2
        let path = Array(bytes[2..<(2 + length)])
        return Array(bytes[(2 + length)...]) == Array(" b/".utf8) + path ? String(decoding: path, as: UTF8.self) : nil
    }
    private static func quotedToken(_ text: inout Substring) -> String? {
        guard text.first == "\"" else { return nil }
        var escaped = false, end = text.index(after: text.startIndex)
        while end < text.endIndex {
            let c = text[end]
            if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { break }
            end = text.index(after: end)
        }
        guard end < text.endIndex else { return nil }
        let token = unquote(String(text[text.startIndex...end]))
        text = text[text.index(after: end)...]
        return token
    }
    /// Undoes git's C-style path quoting (`"a/caf\303\251"`).
    public static func unquote(_ text: String) -> String {
        guard text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") else { return text }
        var bytes: [UInt8] = []
        let scalars = Array(text.dropFirst().dropLast().utf8)
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            guard c == UInt8(ascii: "\\"), i + 1 < scalars.count else { bytes.append(c); i += 1; continue }
            let next = scalars[i + 1]
            switch next {
            case UInt8(ascii: "n"): bytes.append(10); i += 2
            case UInt8(ascii: "t"): bytes.append(9); i += 2
            case UInt8(ascii: "r"): bytes.append(13); i += 2
            case UInt8(ascii: "a"): bytes.append(7); i += 2
            case UInt8(ascii: "b"): bytes.append(8); i += 2
            case UInt8(ascii: "f"): bytes.append(12); i += 2
            case UInt8(ascii: "v"): bytes.append(11); i += 2
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                var value = 0, j = i + 1
                while j < scalars.count, j < i + 4, (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(scalars[j]) { value = value * 8 + Int(scalars[j] - UInt8(ascii: "0")); j += 1 }
                bytes.append(UInt8(truncatingIfNeeded: value)); i = j
            default: bytes.append(next); i += 2
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct ReviewHunk: Equatable, Sendable {
    public var oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
    public var removed: [String] = [], added: [String] = []
    public var oldMissingNewline = false, newMissingNewline = false
    /// The first new-side line that follows this hunk's removed lines.
    var insertionPoint: Int { newCount > 0 ? newStart : newStart + 1 }
}

public struct ReviewDiffFile: Equatable, Sendable {
    public enum Status: String, Sendable { case added, deleted, modified, renamed, copied }
    /// The new path; for a deleted file, its old path.
    public var path: String
    public var oldPath: String?
    public var status: Status = .modified
    public var binary = false
    public var oldMode: String?, newMode: String?
    public var oldBlob: String?, newBlob: String?
    public var hunks: [ReviewHunk] = []
    /// Why the file is one unit, or nil when each hunk is a unit.
    public var wholeReason: String?
    /// Unit numbers in this file, and the unit of each hunk.
    public var units: [Int] = []
    public var hunkUnits: [Int] = []
    /// An untracked file (only in uncommitted changes).
    public var untracked = false
    /// An untracked text file whose content wasn't read (too large, or past the
    /// load's budget): its line count. The page offers to load it.
    public var unloadedLines: Int?
    public var byteSize: Int?
    public var symlink = false
    /// Why an entry has no lines to show, such as an untracked folder.
    public var notice: String?

    public init(path: String) { self.path = path }
    public var addedCount: Int { hunks.reduce(0) { $0 + $1.added.count } + (unloadedLines ?? 0) }
    public var removedCount: Int { hunks.reduce(0) { $0 + $1.removed.count } }
    /// The path shown for the file: `old → new` for renames.
    public var displayPath: String { oldPath.map { $0 != path && (status == .renamed || status == .copied) ? $0 + " → " + path : path } ?? path }
    var blobsKnown: Bool { (oldBlob?.count ?? 0) >= 40 && (newBlob?.count ?? 0) >= 40 }
    var modeChanged: Bool { oldMode != nil && newMode != nil && oldMode != newMode && status == .modified }

    func wholeFileReason(limit: Int) -> String? {
        if let lines = unloadedLines { return "not loaded (\(lines) lines)" }
        if let notice { return notice }
        if binary { return "binary file" }
        switch status {
        case .renamed: return "renamed"
        case .copied: return "copied"
        default: break
        }
        if hunks.isEmpty { return status == .added ? "new empty file" : status == .deleted ? "deleted empty file" : modeChanged ? "mode change" : "file change" }
        if addedCount + removedCount > limit { return "large file (\(addedCount + removedCount) changed lines)" }
        return nil
    }

    /// The file as display rows: unchanged lines from `newLines` (the file at the
    /// diff's new side) with each hunk's removed and added lines in place. Without
    /// `newLines` (a deleted or binary file, or content that couldn't be read),
    /// only the changed lines.
    public func rows(newLines: [String]?) -> [ReviewRow] {
        var rows: [ReviewRow] = []
        let ordered = hunks.indices.sorted { hunks[$0].insertionPoint < hunks[$1].insertionPoint }
        var unitLines: [Int: Int] = [:]
        func changed(_ h: Int) {
            let hunk = hunks[h], unit = h < hunkUnits.count ? hunkUnits[h] : nil
            for (k, text) in hunk.removed.enumerated() {
                let n = (unit.map { unitLines[$0, default: 0] } ?? 0) + 1
                if let unit { unitLines[unit] = n }
                rows.append(ReviewRow(kind: .removed, oldLine: hunk.oldStart + k, newLine: nil, text: text, unit: unit, unitLine: n, hunk: h))
            }
            for (k, text) in hunk.added.enumerated() {
                let n = (unit.map { unitLines[$0, default: 0] } ?? 0) + 1
                if let unit { unitLines[unit] = n }
                rows.append(ReviewRow(kind: .added, oldLine: nil, newLine: hunk.newStart + k, text: text, unit: unit, unitLine: n, hunk: h))
            }
        }
        guard let lines = newLines else {
            for h in ordered { changed(h) }
            return rows
        }
        var old = 1, new = 1
        for h in ordered {
            let hunk = hunks[h]
            while new < hunk.insertionPoint, new <= lines.count {
                rows.append(ReviewRow(kind: .context, oldLine: old, newLine: new, text: lines[new - 1], unit: nil, unitLine: nil))
                old += 1; new += 1
            }
            changed(h)
            old = hunk.oldCount > 0 ? hunk.oldStart + hunk.oldCount : hunk.oldStart + 1
            new = hunk.newCount > 0 ? hunk.newStart + hunk.newCount : hunk.newStart + 1
        }
        while new <= lines.count {
            rows.append(ReviewRow(kind: .context, oldLine: old, newLine: new, text: lines[new - 1], unit: nil, unitLine: nil))
            old += 1; new += 1
        }
        return rows
    }
}

/// One change unit: a hunk, or a whole file.
public struct ReviewUnit: Equatable, Sendable {
    public var number: Int
    /// Identity across diffs: the file plus a hash of the unit's content, and
    /// `#n` for the n-th identical unit in that file. Line numbers aren't part of
    /// it, so a unit keeps its key when other changes move it.
    public var key: String
    public var file: Int
    /// Its hunk; nil for a whole-file unit.
    public var hunk: Int?
    /// Removed plus added lines.
    public var lineCount: Int
    public var wholeReason: String?
    public var isWhole: Bool { hunk == nil }
    public var label: String { "U\(number)" }
}

public struct ReviewRow: Equatable, Sendable {
    public enum Kind: Sendable { case context, added, removed }
    public var kind: Kind
    public var oldLine: Int?
    public var newLine: Int?
    public var text: String
    public var unit: Int?
    /// The line's number within its unit (removed lines first, then added).
    public var unitLine: Int?
    /// The hunk a changed line is in, so a side-by-side diff (#308) pairs lines of one hunk only.
    public var hunk: Int? = nil
}

/// Splits file text into lines the way git counts them: at LF bytes, keeping a
/// CR that ends a line (a CRLF file's lines end in "\r", as in git's diff).
public func reviewLines(_ text: String) -> [String] { reviewLines(Data(text.utf8)) }
public func reviewLines(_ data: Data) -> [String] {
    var lines = data.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    if lines.last == "" { lines.removeLast() }
    return lines
}
