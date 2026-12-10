import Foundation
import YmuxProtocol

/// Guided review over the host API (feature `review`; docs/host-api.md, "Review (v2)"):
/// guides to and from the JSON `WorkspaceGoal.reviewGuides` carries, and the git part of
/// a `ReviewSource` to and from `review.source`. Both directions live here.
enum HostReviewMapping {
    // MARK: Guides

    /// Each guide as the host stores it (`StoreRows.encoder`'s plain JSON), so whatever a guide
    /// holds reaches the client, and a client decodes what its own version knows. A goal
    /// with no guides sends none. Unchanged guides reuse their JSON (`GuideCache`), so a
    /// batch for a goal whose guides didn't change costs an equality check per guide.
    static func wire(_ guides: [ReviewGuide]?) -> [HostAPI.JSONValue]? {
        guard let guides, !guides.isEmpty else { return nil }
        return guides.compactMap { GuideCache.shared.wire($0) }
    }
    /// The client's guides from the wire; one it can't read is left out.
    static func guides(_ values: [HostAPI.JSONValue]?) -> [ReviewGuide]? {
        guard let values, !values.isEmpty else { return nil }
        return values.compactMap { GuideCache.shared.guide($0) }
    }

    /// Guides converted lately, by guide ID; a lookup checks the value is the same.
    final class GuideCache: @unchecked Sendable {
        static let shared = GuideCache()
        private let lock = NSLock()
        private var wired: [String: (guide: ReviewGuide, value: HostAPI.JSONValue)] = [:]
        private var decoded: [String: (value: HostAPI.JSONValue, guide: ReviewGuide)] = [:]
        static let limit = 2000

        func remove(guideIDs: Set<String>) {
            lock.withLock {
                for id in guideIDs { wired[id] = nil; decoded[id] = nil }
            }
        }

        func wire(_ guide: ReviewGuide) -> HostAPI.JSONValue? {
            if let hit = lock.withLock({ wired[guide.id] }), hit.guide == guide { return hit.value }
            guard let data = try? JSONEncoder().encode(guide), let value = try? JSONDecoder().decode(HostAPI.JSONValue.self, from: data) else { return nil }
            lock.withLock { if wired.count >= Self.limit { wired = [:] }; wired[guide.id] = (guide, value) }
            return value
        }
        func guide(_ value: HostAPI.JSONValue) -> ReviewGuide? {
            guard case .object(let fields) = value, case .string(let id)? = fields["id"] else { return nil }
            if let hit = lock.withLock({ decoded[id] }), hit.value == value { return hit.guide }
            // JSONEncoder writes a Double exactly (a date) and a whole one without ".0" (an Int field);
            // JSONSerialization, through `JSONValue.any`, is the fallback.
            func decode(_ data: Data?) -> ReviewGuide? { data.flatMap { try? JSONDecoder().decode(ReviewGuide.self, from: $0) } }
            guard let guide = decode(try? JSONEncoder().encode(value)) ?? decode(try? JSONSerialization.data(withJSONObject: value.any)) else { return nil }
            lock.withLock { if decoded.count >= Self.limit { decoded = [:] }; decoded[id] = (value, guide) }
            return guide
        }
    }

    // MARK: Diffs

    static func wire(_ file: ReviewDiffFile) -> HostAPI.ReviewFile {
        func flag(_ value: Bool) -> Bool? { value ? true : nil }
        return HostAPI.ReviewFile(
            path: file.path, oldPath: file.oldPath, status: file.status.rawValue, binary: flag(file.binary), oldMode: file.oldMode, newMode: file.newMode,
            oldBlob: file.oldBlob, newBlob: file.newBlob,
            hunks: file.hunks.map { HostAPI.ReviewHunk(oldStart: $0.oldStart, oldCount: $0.oldCount, newStart: $0.newStart, newCount: $0.newCount, removed: $0.removed, added: $0.added,
                                                       oldMissingNewline: flag($0.oldMissingNewline), newMissingNewline: flag($0.newMissingNewline)) },
            untracked: flag(file.untracked), unloadedLines: file.unloadedLines, byteSize: file.byteSize, symlink: flag(file.symlink), notice: file.notice)
    }
    /// The files as git gave them; units and whole-file reasons are worked out again
    /// (`ReviewDiff.number`), as for a diff read here.
    static func diff(_ files: [HostAPI.ReviewFile]) -> ReviewDiff {
        let parsed = files.map { w -> ReviewDiffFile in
            var file = ReviewDiffFile(path: w.path)
            file.oldPath = w.oldPath; file.status = ReviewDiffFile.Status(rawValue: w.status) ?? .modified; file.binary = w.binary == true
            file.oldMode = w.oldMode; file.newMode = w.newMode; file.oldBlob = w.oldBlob; file.newBlob = w.newBlob
            file.hunks = w.hunks.map { h in
                var hunk = ReviewHunk(oldStart: h.oldStart, oldCount: h.oldCount, newStart: h.newStart, newCount: h.newCount, removed: h.removed, added: h.added)
                hunk.oldMissingNewline = h.oldMissingNewline == true; hunk.newMissingNewline = h.newMissingNewline == true
                return hunk
            }
            file.untracked = w.untracked == true; file.unloadedLines = w.unloadedLines; file.byteSize = w.byteSize; file.symlink = w.symlink == true; file.notice = w.notice
            return file
        }
        return ReviewDiff.number(parsed, wholeFileLineLimit: ReviewDiff.wholeFileLineLimit)
    }

    static func wire(_ anchor: ReviewAnchor) -> HostAPI.ReviewAnchor {
        HostAPI.ReviewAnchor(file: anchor.file, side: anchor.side, start: anchor.start, end: anchor.end, head: anchor.head, lines: anchor.lines)
    }
    static func anchor(_ w: HostAPI.ReviewAnchor) -> ReviewAnchor {
        ReviewAnchor(file: w.file, side: w.side, start: w.start, end: w.end, head: w.head, lines: w.lines)
    }

    // MARK: Sources

    /// What `review.source` answers: `source`'s git part, bounded. Past
    /// `ReviewSource.maximumBytes` the file contents are left out (the page then shows
    /// changed lines only, and says why); a diff that is still too large is an error.
    static func wire(_ source: ReviewSource, host: String, maximumBytes: Int = HostAPI.ReviewSource.maximumBytes) -> HostAPI.ReviewSource {
        var w = HostAPI.ReviewSource(guideID: source.guideID, version: source.version, isLatest: source.isLatest, worktree: source.worktree, head: source.head,
                                     branch: source.branch, checkoutHead: source.checkoutHead, commitsSince: source.commitsSince, rewritten: source.rewritten,
                                     uncommittedSince: source.uncommittedSince, files: source.diff.files.map { wire($0) }, contents: source.contents,
                                     uncommitted: source.uncommitted.map { $0.files.map { wire($0) } }, uncommittedContents: source.uncommittedContents,
                                     error: source.error, notes: source.notes, uncommittedPending: source.workingTreePending ? true : nil)
        for (sha, result) in source.commits {
            switch result {
            case .success(let diff): w.commits[sha] = HostAPI.ReviewCommitDiff(files: diff.files.map { wire($0) })
            case .failure(let error): w.commits[sha] = HostAPI.ReviewCommitDiff(error: error.localizedDescription)
            }
        }
        guard size(w) > maximumBytes else { return w }
        w.contents = [:]; w.uncommittedContents = [:]
        w.notes.append("This change is too large to send its unchanged lines from \(host), so only the changed lines are shown.")
        let size = size(w)
        guard size > maximumBytes else { return w }
        return HostAPI.ReviewSource(guideID: source.guideID, version: source.version, isLatest: source.isLatest, worktree: source.worktree, head: source.head,
                                    branch: source.branch, checkoutHead: source.checkoutHead,
                                    error: "This change is too large to show from \(host) (about \(size / 1024 / 1024) MB of diff, at most \(maximumBytes / 1024 / 1024) MB). Review it on \(host) itself, or ask the lead to split it.")
    }

    /// About how many bytes the response's text takes: each line plus its quotes and comma.
    static func size(_ w: HostAPI.ReviewSource) -> Int {
        func lines(_ list: [String]) -> Int { list.reduce(0) { $0 + $1.utf8.count + 3 } }
        func files(_ list: [HostAPI.ReviewFile]) -> Int { list.reduce(0) { $0 + 200 + $1.path.utf8.count + $1.hunks.reduce(0) { $0 + 80 + lines($1.removed) + lines($1.added) } } }
        return files(w.files) + files(w.uncommitted ?? []) + w.commits.values.reduce(0) { $0 + files($1.files ?? []) }
            + (w.contents.values.map(lines).reduce(0, +)) + (w.uncommittedContents.values.map(lines).reduce(0, +))
    }

    /// The page's source from a host's answer, highlighted here (the host doesn't
    /// highlight: on the Mac that needs JavaScriptCore). Call it off the main actor.
    static func source(_ w: HostAPI.ReviewSource, guide: ReviewGuide, expanded: Set<String>, load: Set<String>, host: String) -> ReviewSource {
        var source = ReviewSource(guideID: w.guideID, version: w.version, isLatest: w.isLatest, worktree: w.worktree, head: w.head, error: w.error)
        source.branch = w.branch; source.checkoutHead = w.checkoutHead; source.commitsSince = w.commitsSince; source.rewritten = w.rewritten
        source.uncommittedSince = w.uncommittedSince; source.diff = diff(w.files); source.contents = w.contents
        source.uncommitted = w.uncommitted.map { diff($0) }; source.uncommittedContents = w.uncommittedContents; source.notes = w.notes
        source.workingTreePending = w.uncommittedPending == true && w.isLatest && w.error == nil
        source.loaded = load; source.remoteHost = host
        for (sha, commit) in w.commits {
            source.commits[sha] = commit.files.map { .success(diff($0)) } ?? .failure(YmuxError.message(commit.error ?? "This commit can't be shown"))
        }
        source.highlight(guide, expanded: expanded)
        return source
    }
}
