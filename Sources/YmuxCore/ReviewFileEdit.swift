import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The working file the reviewer opened. The editor sees LF, while saving uses
/// the original file's line separators and final-newline convention.
public struct ReviewFileEdit: Sendable {
    public let path: String
    public let text: String
    public internal(set) var line: Int?
    public var lines: ClosedRange<Int>? { selection?.lines }
    let guideID: String
    let worktree: String
    private let bytes: Data
    private let info: stat
    private var selection: Selection? = nil

    private struct Selection: Sendable {
        let lines: ClosedRange<Int>
        let span: Range<Int>
        /// When the last lines of a file without a final newline are deleted,
        /// the preceding separator must be dropped as well.
        let precedingSeparator: Int?
        let preferCRLF: Bool
    }

    /// Also used by the diff to explain why its Edit control is disabled.
    public static func unavailable(guide: ReviewGuide, remote: String? = nil) -> String? {
        if let remote { return "This checkout is on \(remote). Use Open in VS Code to edit it." }
        if guide.pullRequest != nil { return "Editing is disabled for someone else's pull request. Fetch can replace its checkout." }
        return nil
    }

    public func isChanged(_ edited: String) -> Bool { !text.utf8.elementsEqual(edited.utf8) }

    enum WriteResult {
        case unchanged
        case conflict(ReviewFileEdit)
        case rangeConflict
        case saved(Change)
    }

    struct Change {
        let before: ClosedRange<Int>?
        let after: ClosedRange<Int>?

        var detail: String {
            func range(_ lines: ClosedRange<Int>) -> String {
                lines.lowerBound == lines.upperBound ? String(lines.lowerBound) : "\(lines.lowerBound)-\(lines.upperBound)"
            }
            return [before.map { "Before: lines \(range($0))." }, after.map { "After: lines \(range($0))." }].compactMap { $0 }.joined(separator: " ")
        }
    }

    static func read(guideID: String, worktree: String, path: String, line: Int?) throws -> ReviewFileEdit {
        let repo = try ReviewRepository.open(worktree)
        // Foundation coalesces macOS's /private/var back to the /var symlink,
        // but the directory-descriptor walk needs the physical checkout root.
        let root = GoalMoveGit.realPath(repo.path)
        return try withParent(root, path: path) { parent, name in
            try read(guideID: guideID, worktree: root, path: path, line: line, parent: parent, name: name)
        }
    }

    /// Keep the disk snapshot for conflict detection; only decode the selected
    /// text for the editor. The expected lines come from the diff it was opened on.
    static func readRange(guideID: String, worktree: String, path: String, lines: ClosedRange<Int>,
                          line: Int, expected: [String]? = nil, padding: Int = 0) throws -> ReviewFileEdit {
        let repo = try ReviewRepository.open(worktree)
        let root = GoalMoveGit.realPath(repo.path)
        return try withParent(root, path: path) { parent, name in
            let (bytes, info) = try readBytes(parent: parent, name: name)
            try validateTextBytes(bytes)
            try validateUTF8(bytes)

            var spans: [Range<Int>] = []
            var start = bytes.startIndex, lfCount = 0, crlfCount = 0
            for index in bytes.indices where bytes[index] == 10 {
                spans.append(start..<(index + 1))
                if start < index, bytes[index - 1] == 13 { crlfCount += 1 }
                lfCount += 1
                start = index + 1
            }
            if start < bytes.endIndex { spans.append(start..<bytes.endIndex) }

            let moved: Int
            if let expected {
                guard expected.count == lines.count, !expected.isEmpty, expected.count <= spans.count else { throw rangeMoved }
                let needles = expected.map { Array($0.utf8) }
                func matches(_ start: Int) -> Bool {
                    for (span, needle) in zip(spans[start..<(start + needles.count)], needles) {
                        var end = span.upperBound
                        if bytes[end - 1] == 10 {
                            end -= 1
                            if end > span.lowerBound, bytes[end - 1] == 13 { end -= 1 }
                        }
                        if !bytes[span.lowerBound..<end].elementsEqual(needle) { return false }
                    }
                    return true
                }
                let nominal = lines.lowerBound - 1
                if nominal >= 0, nominal <= spans.count - needles.count, matches(nominal) {
                    moved = 0
                } else {
                    // A unique exact match can recover from line insertions above.
                    var match: Int?
                    for index in 0...(spans.count - needles.count) where matches(index) {
                        guard match == nil else { throw rangeMoved }
                        match = index
                    }
                    guard let match else { throw rangeMoved }
                    moved = match - nominal
                }
            } else {
                moved = 0
            }
            let first = lines.lowerBound + moved, last = lines.upperBound + moved
            guard lines.contains(line), first > 0, last <= spans.count else { throw rangeMoved }
            let lower = max(1, first - padding), upper = min(spans.count, last + padding)
            let span = spans[lower - 1].lowerBound..<spans[upper - 1].upperBound
            var precedingSeparator: Int?
            if upper == spans.count, bytes.last != 10, span.lowerBound > 0 {
                let lf = span.lowerBound - 1
                precedingSeparator = lf > 0 && bytes[lf - 1] == 13 ? lf - 1 : lf
            }
            let selection = Selection(lines: lower...upper, span: span, precedingSeparator: precedingSeparator,
                                      preferCRLF: crlfCount > lfCount / 2)
            let decoded = try decoded(Data(bytes[span]))
            // HTML textareas normalize standalone CR too. Keep such ranges in
            // the native editor, where unrelated characters won't turn into LF.
            guard !decoded.utf8.contains(13) else {
                throw YmuxError.message("These lines contain standalone carriage returns. Use Edit to open the whole file.")
            }
            let text = decoded.hasSuffix("\n") ? String(decoded.dropLast()) : decoded
            return ReviewFileEdit(path: path, text: text, line: line + moved, guideID: guideID, worktree: root,
                                  bytes: bytes, info: info, selection: selection)
        }
    }

    private static var rangeMoved: YmuxError {
        .message("These lines no longer match the checkout. Refresh the review and use its uncommitted diff, or open the whole file.")
    }

    // Serialize in-app writes, including edits of the same file from two windows.
    private static let writes = NSLock()

    func write(_ edited: String) throws -> WriteResult {
        try Self.writes.withLock {
            try Self.withParent(worktree, path: path) { parent, name in
                let (current, currentInfo) = try Self.readBytes(parent: parent, name: name)
                guard Self.matches(info, currentInfo), bytes == current else { return try conflict(bytes: current, info: currentInfo) }
                guard isChanged(edited) else { return .unchanged }
                let span = selection?.span ?? bytes.startIndex..<bytes.endIndex
                let original = selection == nil ? bytes : Data(bytes[span])
                let originalText = selection == nil ? text : try Self.decoded(original)
                let (output, change) = try Self.encoded(edited, original: original, text: originalText,
                                                         lineOffset: (selection?.lines.lowerBound ?? 1) - 1,
                                                         rangeCRLF: selection?.preferCRLF)
                guard let change else { return .unchanged }

                let temporary = ".ymux-edit-" + UUID().uuidString
                let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else { throw Self.ioError() }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                defer { try? handle.close(); _ = unlinkat(parent, temporary, 0) }
                // Atomic replacement needs a new inode. Copy the untouched prefix
                // and suffix verbatim, and only encode the selected lines.
                let prefixEnd = output.isEmpty ? selection?.precedingSeparator ?? span.lowerBound : span.lowerBound
                try handle.write(contentsOf: bytes[..<prefixEnd])
                try handle.write(contentsOf: output)
                try handle.write(contentsOf: bytes[span.upperBound...])
                guard fchmod(descriptor, currentInfo.st_mode & 0o7777) == 0 else { throw Self.ioError() }
                try handle.synchronize()

                // Verify the checkout path still names this directory and file after
                // staging the new bytes. Renaming within the pinned directory is atomic.
                return try Self.withParent(worktree, path: path) { finalParent, _ in
                    var original = stat(), final = stat(), named = stat()
                    guard fstat(parent, &original) == 0, fstat(finalParent, &final) == 0 else { throw Self.ioError() }
                    guard original.st_dev == final.st_dev, original.st_ino == final.st_ino else {
                        throw YmuxError.message("The file's folder changed. Reopen the editor to continue.")
                    }
                    guard fstatat(finalParent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.ioError() }
                    guard Self.matches(currentInfo, named) else {
                        if selection != nil { return .rangeConflict }
                        let (newBytes, newInfo) = try Self.readBytes(parent: finalParent, name: name)
                        return try conflict(bytes: newBytes, info: newInfo)
                    }
                    guard renameat(parent, temporary, finalParent, name) == 0 else { throw Self.ioError() }
                    return .saved(change)
                }
            }
        }
    }

    private func conflict(bytes: Data, info: stat) throws -> WriteResult {
        if selection != nil { return .rangeConflict }
        let current = ReviewFileEdit(path: path, text: try Self.decoded(bytes), line: line, guideID: guideID,
                                     worktree: worktree, bytes: bytes, info: info)
        return .conflict(current)
    }

    /// Open each directory relative to the last descriptor. This rejects a
    /// symlink anywhere in the path and avoids resolving a mutable path as part of a write.
    private static func withParent<T>(_ worktree: String, path: String, _ body: (Int32, String) throws -> T) throws -> T {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.last, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git" }),
              !path.utf8.contains(0) else {
            throw YmuxError.message("Choose a file inside the checkout.")
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var parent = open("/", flags)
        guard parent >= 0 else { throw ioError() }
        defer { _ = close(parent) }
        for part in worktree.split(separator: "/").map(String.init) + parts.dropLast() {
            let child = openat(parent, part, flags)
            guard child >= 0 else { throw ioError() }
            _ = close(parent)
            parent = child
        }
        return try body(parent, name)
    }

    private static func read(guideID: String, worktree: String, path: String, line: Int?, parent: Int32, name: String) throws -> ReviewFileEdit {
        let (bytes, info) = try readBytes(parent: parent, name: name)
        return ReviewFileEdit(path: path, text: try decoded(bytes), line: line, guideID: guideID, worktree: worktree, bytes: bytes, info: info)
    }

    private static func readBytes(parent: Int32, name: String) throws -> (Data, stat) {
        let descriptor = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ioError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat(), after = stat()
        guard fstat(descriptor, &before) == 0 else { throw ioError() }
        guard before.st_mode & S_IFMT == S_IFREG else { throw YmuxError.message("Only regular files can be edited.") }
        let bytes = try handle.readToEnd() ?? Data()
        guard fstat(descriptor, &after) == 0 else { throw ioError() }
        guard matches(before, after) else { throw YmuxError.message("The file changed while being read. Try opening it again.") }
        return (bytes, after)
    }

    private static func validateTextBytes(_ bytes: Data) throws {
        // Git's NUL check catches binary data even when it happens to decode as UTF-8.
        // Also reject other ASCII control bytes, apart from text whitespace.
        guard !bytes.contains(where: { ($0 < 32 && $0 != 9 && $0 != 10 && $0 != 12 && $0 != 13) || $0 == 127 }) else {
            throw YmuxError.message("This file contains binary data.")
        }
    }

    private static func validateUTF8(_ bytes: Data) throws {
        // Validate the entire UTF-8 file without making a second, decoded
        // representation of it for a range edit.
        var decoder = UTF8()
        var input = bytes.makeIterator()
        while true {
            switch decoder.decode(&input) {
            case .scalarValue: continue
            case .emptyInput: return
            case .error: throw YmuxError.message("This file is not UTF-8 text.")
            }
        }
    }

    private static func decoded(_ bytes: Data) throws -> String {
        try validateTextBytes(bytes)
        let text = String(decoding: bytes, as: UTF8.self)
        guard bytes.elementsEqual(text.utf8) else { throw YmuxError.message("This file is not UTF-8 text.") }
        return text.replacingOccurrences(of: "\r\n", with: "\n")
    }

    private static func encoded(_ edited: String, original bytes: Data, text: String, lineOffset: Int, rangeCRLF: Bool?) throws -> (Data, Change?) {
        let lf: UInt8 = 10, cr: UInt8 = 13
        let hadFinalNewline = bytes.last == lf
        var normalized = Data(try Self.decoded(Data(edited.utf8)).utf8)
        if hadFinalNewline {
            // A range's buffer excludes its boundary separator. A trailing LF
            // typed in it represents an extra blank line before that boundary.
            let addSeparator = rangeCRLF == nil ? normalized.last != lf : !normalized.isEmpty
            if addSeparator { normalized.append(lf) }
        } else {
            while normalized.last == lf { normalized.removeLast() }
        }
        let old = Data(text.utf8)
        guard old != normalized else { return (bytes, nil) }
        func lines(_ data: Data) -> [Data] {
            guard !data.isEmpty else { return [] }
            var result = data.split(separator: lf, omittingEmptySubsequences: false)
            if data.last == lf { result.removeLast() }
            return result
        }
        let before = lines(old), after = lines(normalized)
        let prefix = zip(before, after).prefix(while: { $0.0 == $0.1 }).count
        let suffix = zip(before.dropFirst(prefix).reversed(), after.dropFirst(prefix).reversed()).prefix(while: { $0.0 == $0.1 }).count
        let oldEnd = before.count - suffix, newEnd = after.count - suffix
        let change = Change(before: prefix < oldEnd ? (lineOffset + prefix + 1)...(lineOffset + oldEnd) : nil,
                            after: prefix < newEnd ? (lineOffset + prefix + 1)...(lineOffset + newEnd) : nil)

        let endingCount = hadFinalNewline ? before.count : max(0, before.count - 1)
        let endings = lines(bytes).prefix(endingCount).map { $0.last == cr }
        let preferCRLF = rangeCRLF ?? (endings.filter { $0 }.count > endings.count / 2)
        var result = Data()
        for (index, line) in after.enumerated() {
            result.append(line)
            if index + 1 == after.count && normalized.last != lf { break }
            // In a mixed-ending file, keep unchanged lines' separators across
            // insertions and deletions. New lines use the predominant separator.
            let original = index >= newEnd ? oldEnd + index - newEnd : index
            let useCRLF = original < endings.count && (index >= newEnd || original < oldEnd) ? endings[original] : preferCRLF
            if useCRLF { result.append(cr) }
            result.append(lf)
        }
        return (result, change)
    }

    private static func matches(_ a: stat, _ b: stat) -> Bool {
        guard a.st_dev == b.st_dev, a.st_ino == b.st_ino, a.st_mode == b.st_mode, a.st_size == b.st_size else { return false }
        #if canImport(Darwin)
        let (am, bm, ac, bc) = (a.st_mtimespec, b.st_mtimespec, a.st_ctimespec, b.st_ctimespec)
        #else
        let (am, bm, ac, bc) = (a.st_mtim, b.st_mtim, a.st_ctim, b.st_ctim)
        #endif
        return am.tv_sec == bm.tv_sec && am.tv_nsec == bm.tv_nsec && ac.tv_sec == bc.tv_sec && ac.tv_nsec == bc.tv_nsec
    }

    private static func ioError() -> YmuxError {
        let code = errno
        switch code {
        case ENOENT: return .message("The file no longer exists in the checkout.")
        case ELOOP, ENOTDIR: return .message("Symbolic links and paths through them cannot be edited.")
        default: return .message("Couldn't access the checkout file: " + String(cString: strerror(code)))
        }
    }
}

public enum ReviewFileSaveResult: Sendable {
    case unchanged
    case conflict(ReviewFileEdit)
    case rangeConflict
    /// The file is saved even if recording the notification failed.
    case saved(notificationError: String?)
}
