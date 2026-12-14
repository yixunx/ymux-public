import Foundation

/// What the Review tab reads from git for one guide version (#188): the diff
/// from the guide's base to the head shown, file contents for context, and
/// uncommitted changes. Loaded off the main thread; everything the reviewer
/// does afterwards (comments, viewed marks) is applied without reloading.
public struct ReviewSource: Sendable {
    public var guideID: String
    public var version: Int
    public var isLatest: Bool
    public var worktree: String
    /// The head shown: the version's own head (#194), so the page doesn't change
    /// while the reviewer reads it. Only when that commit is gone from the
    /// checkout does the latest version show the checkout's HEAD instead.
    public var head: String
    public var branch: String?
    /// The checkout's HEAD when loaded.
    public var checkoutHead: String?
    /// For the latest version: commits the checkout's HEAD has that the version's
    /// head doesn't, and whether HEAD still descends from it (false after a rebase
    /// or amend). Nil when HEAD is the version's head or git can't say.
    public var commitsSince: Int?
    public var rewritten = false
    /// For the latest version after HEAD moved: how many files have changes not
    /// in any commit. They aren't listed, since they're against another head.
    public var uncommittedSince = 0
    public var diff = ReviewDiff()
    /// "path" → lines at `head`.
    public var contents: [String: [String]] = [:]
    /// Changes not in any commit, with their working-folder contents (latest
    /// version only, while the checkout's HEAD is the head shown).
    public var uncommitted: ReviewDiff?
    public var uncommittedContents: [String: [String]] = [:]
    public var error: String?
    /// For the latest version: the working-tree scan (`readWorkingTree`) hasn't run yet, so
    /// uncommitted changes aren't listed or counted (#291). In a large checkout the scan takes
    /// seconds, so the page shows the commit side first and says it's still checking.
    public var workingTreePending = false
    /// The file contents `readWorkingTree` may still read: what `read` left of its budget.
    var workingTreeBudget = 0
    /// Problems that leave part of the page incomplete without hiding the diff,
    /// such as unchanged lines that couldn't be read.
    public var notes: [String] = []
    /// Syntax highlighting for the diff and the uncommitted changes (round 2).
    public var highlights = ReviewHighlights()
    public var uncommittedHighlights = ReviewHighlights()
    /// Untracked files the reviewer asked to load.
    public var loaded: Set<String> = []
    /// The reply commits the reviewer opened (R4-3), each with its own diff or why it can't be shown.
    public var commits: [String: Result<ReviewDiff, YmuxError>] = [:]
    public var loadedAt = Date()
    /// The host whose checkout this is, when it isn't this Mac's: the page then offers to
    /// copy a file's path instead of opening it in an editor.
    public var remoteHost: String?

    /// Runs git; call it off the main thread. Only the diff itself is required:
    /// when unchanged lines or uncommitted changes can't be read, the page says so
    /// and still shows every changed line (#188 review F8). `load` names untracked
    /// files to read in full. Files shown collapsed aren't highlighted (round 4)
    /// unless they are in `expanded`, the files the reviewer opened. `commits` are
    /// the reply commits whose changes the reviewer opened.
    public static func load(_ guide: ReviewGuide, version number: Int?, load: Set<String> = [], expanded: Set<String> = [], commits: Set<String> = []) -> ReviewSource {
        var source = read(guide, version: number, load: load, commits: commits)
        source.highlight(guide, expanded: expanded)
        return source
    }

    /// `load`'s git part, without highlighting: what a remote host reads for the page
    /// (`review.source`), within `budget` bytes of file contents. Without `workingTree`, the
    /// latest version's source is left `workingTreePending`: the commit side only, for the page
    /// to show while `readWorkingTree` scans the checkout (#291).
    public static func read(_ guide: ReviewGuide, version number: Int?, load: Set<String> = [], commits: Set<String> = [], budget contentBudget: Int = ReviewRepository.contentBudget,
                            workingTree: Bool = true) -> ReviewSource {
        guard let version = guide.version(number) else {
            return ReviewSource(guideID: guide.id, version: number ?? 0, isLatest: true, worktree: guide.worktree, head: "", error: "This guide has no versions")
        }
        let isLatest = version.number == guide.latest?.number
        var source = ReviewSource(guideID: guide.id, version: version.number, isLatest: isLatest, worktree: guide.worktree, head: version.head)
        source.loaded = load
        let repo: ReviewRepository
        do {
            repo = try ReviewRepository.open(guide.worktree)
            source.checkoutHead = repo.head()
            if isLatest, let current = source.checkoutHead, current != version.head {
                if (try? repo.commit(version.head)) == nil {
                    // The version's commit is gone (history rewritten and pruned): show HEAD, with the guide's steps carried over.
                    source.head = current
                    source.notes.append("The commit guide v\(version.number) was written for (\(version.head.prefix(7))) is no longer in the checkout, so this shows its steps over the checkout's HEAD (\(current.prefix(7))).")
                } else {
                    source.commitsSince = repo.commitCount(from: version.head, to: current)
                    source.rewritten = !repo.isAncestor(version.head, of: current)
                }
            }
            source.branch = repo.branch()
            source.diff = try repo.diff(base: version.base, head: source.head)
        } catch { source.error = error.localizedDescription; return source }
        // Only the reply commits the reviewer opened, each bounded (R4-3).
        let named = Set(guide.comments.flatMap { $0.replies.compactMap(\.commit) })
        for sha in commits.intersection(named) {
            do { source.commits[sha] = .success(try repo.commitDiff(sha)) }
            catch { source.commits[sha] = .failure(YmuxError.message(error.localizedDescription)) }
        }
        var paths = Set(source.diff.files.filter { !$0.binary && $0.status != .deleted }.map(\.path))
        for comment in guide.comments { if let anchor = comment.anchor, anchor.side == "new" { paths.insert(ReviewGuides.anchorPath(anchor, diff: source.diff)) } }
        for step in version.steps { for context in step.context { paths.insert(context.file) } }
        var budget = contentBudget
        do {
            let files = try repo.files(paths.map { (source.head, $0) }, budget: budget)
            for path in paths { if let lines = files[source.head + ":" + path] { source.contents[path] = lines; budget -= lines.reduce(0) { $0 + $1.utf8.count + 1 } } }
        } catch { source.notes.append("Unchanged lines around the changes couldn't be read (\(error.localizedDescription)); the changed lines are shown without them.") }
        guard isLatest else { return source }
        source.workingTreePending = true
        source.workingTreeBudget = max(0, budget)
        if workingTree { source.readWorkingTree() }
        return source
    }

    /// `read`'s second phase (#291): the latest version's uncommitted changes, which takes a
    /// scan of the whole working tree (the index's stat of every tracked file, and the walk
    /// for untracked ones). Lists them while the checkout's HEAD is the head shown; otherwise
    /// only counts them for the banner. Untracked files named in `loaded` are read in full.
    /// Does nothing unless `workingTreePending`. Call it off the main thread.
    public mutating func readWorkingTree() {
        guard workingTreePending else { return }
        workingTreePending = false
        // A new time, so the page renders the finished source again (its cache is keyed by it).
        defer { loadedAt = Date() }
        let repo: ReviewRepository
        do { repo = try ReviewRepository.open(worktree) } catch { workingTreeFailed(error.localizedDescription); return }
        if let current = checkoutHead, current != head {
            // Changes against another head than the one shown: counted for the banner, not listed.
            uncommittedSince = (try? repo.uncommittedCount()) ?? 0
            return
        }
        var budget = workingTreeBudget
        do {
            let uncommitted = try repo.uncommitted(load: loaded, budget: budget)
            self.uncommitted = uncommitted
            budget -= uncommitted.files.filter(\.untracked).reduce(0) { $0 + ($1.unloadedLines == nil ? $1.byteSize ?? 0 : 0) }
            for file in uncommitted.files where !file.binary && !file.untracked && file.status != .deleted && budget > 0 {
                if let lines = repo.workingFile(file.path) { uncommittedContents[file.path] = lines; budget -= lines.reduce(0) { $0 + $1.utf8.count + 1 } }
            }
        } catch { workingTreeFailed(error.localizedDescription) }
    }

    /// The scan for uncommitted changes failed: the page says so and still shows the rest.
    public mutating func workingTreeFailed(_ reason: String) {
        workingTreePending = false
        notes.append(Self.workingTreeNote(reason))
    }
    static let workingTreeNotePrefix = "Uncommitted changes couldn't be read ("
    static func workingTreeNote(_ reason: String) -> String { workingTreeNotePrefix + reason + "); refresh to try again." }

    /// What the page shows when a read's commit side arrives (#291) while it shows `shown`.
    /// When `shown` is the same guide version read at the same heads with its scan done, the
    /// new commit side keeps `shown`'s uncommitted changes until the new scan replaces them,
    /// so a refresh or an opened file doesn't blank them for the length of a scan; when the
    /// commit side is the same as `shown`'s (a refresh on returning to the app), `shown` itself,
    /// so the page doesn't render twice. Otherwise it is `partial` as is, which says it's still checking.
    public static func showing(_ partial: ReviewSource, over shown: ReviewSource?) -> ReviewSource {
        guard partial.workingTreePending, let shown, !shown.workingTreePending, shown.error == nil, shown.guideID == partial.guideID, shown.version == partial.version,
              shown.head == partial.head, shown.checkoutHead == partial.checkoutHead else { return partial }
        if partial.error == nil, partial.branch == shown.branch, partial.diff == shown.diff, partial.contents == shown.contents, partial.loaded == shown.loaded,
           Set(partial.commits.keys) == Set(shown.commits.keys), partial.notes == shown.notes.filter({ !$0.hasPrefix(workingTreeNotePrefix) }),
           Set(partial.highlights.files.keys) == Set(shown.highlights.files.keys), Set(partial.highlights.added.keys) == Set(shown.highlights.added.keys) {
            return shown
        }
        var merged = partial
        merged.workingTreePending = false
        merged.uncommitted = shown.uncommitted; merged.uncommittedContents = shown.uncommittedContents
        merged.uncommittedHighlights = shown.uncommittedHighlights; merged.uncommittedSince = shown.uncommittedSince
        merged.notes += shown.notes.filter { $0.hasPrefix(workingTreeNotePrefix) }
        return merged
    }

    /// How long a load waits for the working-tree scan before the page shows the commit side
    /// alone (#291), so that a small checkout's page doesn't flash "Checking…" first.
    public static let workingTreePatience: UInt64 = 150_000_000

    /// A load in two phases (#291). `first` reads the commit side (`read` without
    /// `workingTree`); when it left the scan pending, `second` finishes the source from it.
    /// If `second` takes longer than `patience` nanoseconds, `partial` gets `first`'s source to
    /// show meanwhile. Returns the finished source. `second` runs to the end even when the
    /// caller's task is cancelled, so its result can still be kept for the next visit.
    public static func phased(patience: UInt64 = workingTreePatience, first: @Sendable () async -> ReviewSource,
                              second: @escaping @Sendable (ReviewSource) async -> ReviewSource,
                              partial: @escaping @Sendable (ReviewSource) async -> Void) async -> ReviewSource {
        let commitSide = await first()
        guard commitSide.workingTreePending else { return commitSide }
        let finishing = Task.detached(priority: .userInitiated) { await second(commitSide) }
        return await withTaskGroup(of: ReviewSource?.self) { group in
            group.addTask { await finishing.value }
            group.addTask { try? await Task.sleep(nanoseconds: patience); return nil }
            var finished: ReviewSource?
            while finished == nil, let next = await group.next() {
                if let next { finished = next } else { await partial(commitSide) }
            }
            group.cancelAll()
            return finished ?? commitSide
        }
    }

    /// Roughly how much memory the source holds (text bytes), for `ReviewSourceCache`.
    public var estimatedBytes: Int {
        func lines(_ list: [String]) -> Int { list.reduce(0) { $0 + $1.utf8.count + 16 } }
        func changes(_ d: ReviewDiff?) -> Int { (d?.files ?? []).reduce(0) { $0 + 256 + $1.hunks.reduce(0) { $0 + 64 + lines($1.added) + lines($1.removed) } } }
        func marks(_ h: ReviewHighlights) -> Int {
            h.files.values.map(lines).reduce(0, +) + h.removed.values.reduce(0) { $0 + lines(Array($1.values)) } + h.added.values.reduce(0) { $0 + lines(Array($1.values)) }
                + h.contexts.values.reduce(0) { $0 + $1.map(lines).reduce(0, +) }
        }
        let commitDiffs = commits.values.reduce(0) { total, result in if case .success(let d) = result { return total + changes(d) }; return total }
        return 1024 + changes(diff) + changes(uncommitted) + commitDiffs + contents.values.map(lines).reduce(0, +) + uncommittedContents.values.map(lines).reduce(0, +)
            + marks(highlights) + marks(uncommittedHighlights)
    }

    /// Syntax highlighting for what `read` loaded (`load`'s last part; on the Mac, also for
    /// a remote host's source). Collapsed files aren't highlighted unless in `expanded`.
    public mutating func highlight(_ guide: ReviewGuide, expanded: Set<String>) {
        guard error == nil, let version = guide.version(version) else { return }
        highlights = ReviewHighlights.make(diff, contents: contents, contexts: version.steps, skip: ReviewCollapsing.collapsedFiles(version, diff: diff).subtracting(expanded))
        highlightUncommitted(expanded: expanded)
    }
    /// `highlight`'s part for the uncommitted changes, after `readWorkingTree`.
    public mutating func highlightUncommitted(expanded: Set<String>) {
        guard error == nil, let uncommitted else { return }
        let skip = Set(uncommitted.files.map(\.path).filter { ReviewCollapsing.automatic($0) != nil }).subtracting(expanded)
        uncommittedHighlights = ReviewHighlights.make(uncommitted, contents: uncommittedContents, skip: skip)
    }
    public init(guideID: String, version: Int, isLatest: Bool, worktree: String, head: String, error: String? = nil) {
        self.guideID = guideID; self.version = version; self.isLatest = isLatest; self.worktree = worktree; self.head = head; self.error = error
    }
}

/// The matching lines on the diff’s new side for an inline edit.
public struct ReviewInlineEditTarget: Sendable {
    public let line: Int
    public let lines: ClosedRange<Int>
    let expected: [String]
}

/// A guide version laid over its loaded source: which units each step holds now,
/// what is unassigned, viewed state and where comments sit.
public struct ReviewPresentation {
    public struct StepState {
        public var number: Int
        public var step: ReviewStep
        public var fingerprint: String
        public var viewed: Bool
        public var canMarkViewed: Bool
        /// Marked viewed before, but its content changed since.
        public var changed: Bool
        public var lineCount: Int
        /// References to units that are no longer in the diff.
        public var lost: Int
        public var openComments: Int
    }
    public struct PlacedComment {
        public var comment: ReviewComment
        /// The file and lines the comment is on now; nil for step comments and outdated ones.
        public var path: String?
        public var range: ClosedRange<Int>?
        public var outdated: Bool
    }
    public var guide: ReviewGuide
    public var version: ReviewGuideVersion
    public var source: ReviewSource
    /// The saved guide is visible while its first checkout read runs.
    public let readingCheckout: Bool
    /// An actual diff was read. An empty diff can still be a successful read.
    public var hasDiff: Bool { !readingCheckout && source.error == nil }

    public var assignment: ReviewGuides.Assignment
    public var steps: [StepState]
    public var summaryFingerprint: String
    public var summaryViewed: Bool
    /// Unresolved comments on the summary (#203).
    public var summaryOpenComments = 0
    public var comments: [PlacedComment]
    /// Units the guide shows collapsed (unit number → the agent's reason, possibly empty).
    public var collapsedUnits: [Int: String] = [:]
    /// The committed diff's lines in code and in tests (#448), with the shown version's marks.
    public var lineSplit = ReviewLineSplit()
    /// Agent authors by session ID, as the page names them (round 4): "Lead · claude-opus-5-5".
    public var authors: [String: String] = [:]
    /// How the page names an author: "You", the app's label for an agent's
    /// session, else a name from what was stored with the message.
    public func author(_ id: String, stored name: String?) -> String {
        if id == "human" { return "You" }
        if let label = authors[id] { return label }
        // A lead's conversation is titled "Goal · <goal title>".
        guard let name, !name.isEmpty else { return "Agent" }
        return name.hasPrefix("Goal · ") ? "Lead" : name
    }
    /// The latest version is shown over another head than its own: only when its
    /// own commit is gone from the checkout (#194).
    public var drifted: Bool { source.isLatest && source.error == nil && !source.head.isEmpty && source.head != version.head }
    /// The latest version is shown at its own head, and the checkout has moved on
    /// since (new commits, a rewritten HEAD, or uncommitted changes counted but not listed).
    public var behind: Bool {
        source.isLatest && source.error == nil && !drifted && ((source.checkoutHead.map { $0 != version.head } ?? false) || source.uncommittedSince > 0)
    }
    /// The banner's line while `behind` (#194): what changed in the checkout
    /// since this version, which the page doesn't show until a new version.
    public var behindText: String? {
        guard behind else { return nil }
        func short(_ sha: String) -> String { String(sha.prefix(7)) }
        var parts: [String] = []
        if let head = source.checkoutHead, head != version.head {
            let heads = "head \(short(version.head)) → \(short(head))"
            if source.rewritten { parts.append("The checkout's history changed since guide v\(version.number) (\(heads), rebased or amended)") }
            else if let count = source.commitsSince { parts.append("\(count) commit\(count == 1 ? "" : "s") since guide v\(version.number) (\(heads))") }
            else { parts.append("The checkout's HEAD moved since guide v\(version.number) (\(heads))") }
        }
        let files = source.uncommittedSince
        if files > 0 { parts.append("\(files) file\(files == 1 ? " has" : "s have") uncommitted changes") }
        return parts.joined(separator: ", and ") + ". This page keeps showing v\(version.number) until you update the guide."
    }
    /// What "Update guide" tells the lead changed since the version was written.
    public var updateDetail: [String] {
        var detail: [String] = []
        if let head = source.checkoutHead, head != version.head {
            let count = source.commitsSince.map { " (\($0) commit\($0 == 1 ? "" : "s") later" + (source.rewritten ? ", and it no longer descends from it" : "") + ")" } ?? ""
            detail.append("The checkout's HEAD is now \(head.prefix(10)); the guide was written for \(version.head.prefix(10))\(count).")
        }
        if !assignment.unassigned.isEmpty { detail.append("Units in no step: " + assignment.unassigned.map { "U\($0)" }.joined(separator: ", ") + " (\(unassignedLineCount) lines).") }
        let changed = steps.filter { $0.lost > 0 }.map { "step \($0.number)" }
        if !changed.isEmpty { detail.append("Changes no longer in the diff: " + changed.joined(separator: ", ") + ".") }
        let files = uncommittedFileCount + source.uncommittedSince
        if files > 0 { detail.append("\(files) file(s) have uncommitted changes.") }
        return detail
    }
    /// The working-tree scan is still running (#291): the banner says so, and so does
    /// Unassigned when the uncommitted changes will be listed there.
    public var checkingWorkingTree: Bool { source.isLatest && source.error == nil && source.workingTreePending }
    /// Uncommitted changes are listed (under Unassigned), not only counted: the checkout's
    /// HEAD is the head shown.
    public var listsUncommitted: Bool { source.checkoutHead.map { $0 == source.head } ?? true }
    public var unassignedLineCount: Int { assignment.unassigned.compactMap { source.diff.unit($0)?.lineCount }.reduce(0, +) + (assignment.unassigned.contains { source.diff.unit($0)?.lineCount == 0 } ? 1 : 0) }
    public var uncommittedFileCount: Int { source.uncommitted?.files.count ?? 0 }
    public func fileEditUnavailable(_ file: ReviewDiffFile) -> String? {
        if let reason = ReviewFileEdit.unavailable(guide: guide, remote: source.remoteHost) { return reason }
        if file.status == .deleted { return "This file was deleted." }
        if file.binary { return "Binary files cannot be edited here." }
        if file.symlink || file.newMode == "160000" { return "Only regular files can be edited." }
        return nil
    }

    /// Nearby lines help the editor find a block that has moved in the
    /// working tree since the diff was read.
    public func fileEditContext(path: String, line: Int, working: Bool) -> ReviewAnchor? {
        let contents = working ? source.uncommittedContents[path] : source.contents[path]
        guard let contents, line > 0, line <= contents.count else { return nil }
        let start = max(1, line - 1), end = min(contents.count, line + 1)
        let lines = contents[(start - 1)..<end].map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        return ReviewAnchor(file: path, side: "new", start: start, end: end, head: source.head, lines: lines)
    }

    /// Context lines close to a change open its block. A line in an expanded
    /// gap opens its own neighborhood.
    public func fileInlineEditTarget(_ file: ReviewDiffFile, line: Int, working: Bool) -> ReviewInlineEditTarget? {
        guard line > 0 else { return nil }
        let pad = ReviewPage.contextLines
        let hunk = file.hunks.filter { $0.newCount > 0 && line >= $0.newStart - pad && line < $0.newStart + $0.newCount + pad }
            .min { a, b in
                func distance(_ h: ReviewHunk) -> Int { max(h.newStart - line, line - (h.newStart + h.newCount - 1), 0) }
                return distance(a) < distance(b)
            }
        let contents = (working ? source.uncommittedContents : source.contents)[file.path]
        let lines: ClosedRange<Int>
        let expected: ArraySlice<String>
        if let hunk {
            let first = min(hunk.newStart, line)
            let last = max(hunk.newStart + hunk.newCount - 1, line)
            lines = first...last
            if let contents, contents.count >= last {
                expected = contents[(first - 1)..<last]
            } else {
                guard hunk.added.count == lines.count else { return nil }
                expected = hunk.added[...]
            }
        } else {
            guard let contents, contents.indices.contains(line - 1) else { return nil }
            lines = line...line
            expected = contents[(line - 1)..<line]
        }
        return ReviewInlineEditTarget(line: line, lines: lines, expected: expected.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 })
    }

    public var viewedCount: Int { steps.filter(\.viewed).count }

    /// Builds the first page entirely from persisted guide data. A missing or
    /// unreadable checkout is reported by the separate source read.
    public init?(guide: ReviewGuide, version number: Int?) {
        guard let version = guide.version(number) else { return nil }
        let source = ReviewSource(guideID: guide.id, version: version.number, isLatest: version.number == guide.latest?.number,
                                  worktree: guide.worktree, head: version.head)
        self.init(guide: guide, source: source, readingCheckout: true)
    }

    public init(guide: ReviewGuide, source: ReviewSource) {
        self.init(guide: guide, source: source, readingCheckout: false)
    }

    private init(guide: ReviewGuide, source: ReviewSource, readingCheckout: Bool) {
        self.guide = guide
        let version = guide.version(source.version) ?? guide.latest!
        self.version = version; self.source = source; self.readingCheckout = readingCheckout
        let diff = source.diff
        let hasDiff = !readingCheckout && source.error == nil
        assignment = hasDiff ? ReviewGuides.assign(version, to: diff, head: source.head, lines: { source.contents[$0] }) : ReviewGuides.Assignment()
        summaryFingerprint = ReviewGuides.summaryFingerprint(version)
        summaryViewed = guide.viewed["summary"] == summaryFingerprint
        summaryOpenComments = guide.comments.filter { $0.isOnSummary && $0.isOpenThread }.count
        if hasDiff {
            let marks = ReviewTestCode.resolve(version.testMarks, diff: diff, carried: assignment.carried)
            lineSplit = ReviewTestCode.split(diff, contents: { source.contents[$0] }, units: marks.units, files: marks.files)
        }
        comments = guide.comments.map { comment in
            guard let anchor = comment.anchor else { return PlacedComment(comment: comment, path: nil, range: nil, outdated: false) }
            // On a content step's text (#417): its lines in the shown version's step.
            if anchor.isText {
                let range = ReviewGuides.reanchorText(anchor, in: comment.stepID.flatMap(version.step))
                return PlacedComment(comment: comment, path: nil, range: range, outdated: range == nil)
            }
            if source.error != nil { return PlacedComment(comment: comment, path: anchor.file, range: nil, outdated: true) }
            if readingCheckout { return PlacedComment(comment: comment, path: anchor.file, range: nil, outdated: false) }
            let range = ReviewGuides.reanchor(anchor, diff: diff, headLines: { source.contents[$0] })
            return PlacedComment(comment: comment, path: ReviewGuides.anchorPath(anchor, diff: diff), range: range, outdated: range == nil)
        }
        let assignment = self.assignment, comments = self.comments
        var collapsed: [Int: String] = [:]
        for (index, step) in version.steps.enumerated() {
            for item in step.collapsed ?? [] {
                // The whole step: the units only it holds.
                let units = item.all == true
                    ? assignment.owners.filter { $0.value.allSatisfy { $0.step == index } }.map(\.key)
                    : item.units.compactMap { assignment.carried[$0].flatMap(diff.unit(key:))?.number }
                for unit in units { collapsed[unit] = item.reason ?? "" }
            }
        }
        collapsedUnits = collapsed
        steps = version.steps.enumerated().map { index, step in
            let fingerprint = ReviewGuides.fingerprint(step, diff: diff, carried: assignment.carried)
            let mark = guide.viewed[step.id]
            let lines = hasDiff ? ReviewGuides.stepLines(step, diff: diff, carried: assignment.carried).values.reduce(0, +) : 0
            let open = comments.filter { $0.comment.stepID == step.id && $0.comment.isOpenThread }.count
            let canMarkViewed = hasDiff || step.isContent
            let viewed = canMarkViewed && ReviewGuides.isViewed(mark, step, diff: diff, carried: assignment.carried)
            return StepState(number: index + 1, step: step, fingerprint: fingerprint, viewed: viewed, canMarkViewed: canMarkViewed,
                             changed: canMarkViewed && mark != nil && !viewed, lineCount: lines, lost: hasDiff ? assignment.lost[index] : 0, openComments: open)
        }
    }

    public func stepState(_ id: String) -> StepState? { steps.first { $0.step.id == id } }
    /// The comment threads a step's page shows, or the summary's, in page order (#204):
    /// comments on the whole step, then those on lines by file and line, then outdated ones.
    /// Like the page, a step's lines show the comments written on that step and those on no
    /// step, in the files the step changes. Resolved threads are included. Other views have none.
    public func threads(on view: ReviewView) -> [PlacedComment] {
        switch view {
        case .summary: return comments.filter { $0.comment.isOnSummary }
        case .step(let id):
            guard let index = steps.firstIndex(where: { $0.step.id == id }) else { return [] }
            let files = source.diff.files.filter { $0.units.contains { assignment.owners[$0]?.contains { $0.step == index } == true } }
            let order = Dictionary(files.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { first, _ in first })
            func key(_ t: PlacedComment) -> (Int, Int) { (t.path.flatMap { order[$0] } ?? .max, t.range?.lowerBound ?? 0) }
            let excerpts = contextPlacements(step: id)
            let onLines = comments.filter { t in
                t.comment.anchor != nil && !t.outdated && excerpts[t.comment.id] == nil && t.path.flatMap { order[$0] } != nil && (t.comment.stepID == id || t.comment.stepID == nil)
            }.sorted { key($0) < key($1) }
            // Then those in the step's context excerpts (#205), excerpt by excerpt.
            let inContext = comments.filter { excerpts[$0.comment.id] != nil }.sorted { (excerpts[$0.comment.id]!, $0.range?.lowerBound ?? 0) < (excerpts[$1.comment.id]!, $1.range?.lowerBound ?? 0) }
            // Those on a content step's text (#417), by line.
            let onText = comments.filter { $0.comment.stepID == id && $0.comment.anchor?.isText == true && !$0.outdated }.sorted { ($0.range?.lowerBound ?? 0) < ($1.range?.lowerBound ?? 0) }
            return comments.filter { $0.comment.stepID == id && $0.comment.anchor == nil } + onText + onLines + inContext + comments.filter { $0.comment.stepID == id && $0.outdated }
        default: return []
        }
    }
    /// The page that shows a thread among the code (#247): the summary, the first step
    /// whose page has it, else All files. Nil when only Comments shows it, such as an
    /// outdated comment on no step or on a step this version doesn't have.
    public func view(showing thread: PlacedComment) -> ReviewView? {
        if thread.comment.isOnSummary { return .summary }
        if let step = steps.first(where: { threads(on: .step($0.step.id)).contains { $0.comment.id == thread.comment.id } }) { return .step(step.step.id) }
        guard thread.comment.anchor != nil, !thread.outdated, let path = thread.path, source.diff.files.contains(where: { $0.path == path }) else { return nil }
        return .all
    }
    /// The step list's Comments row: what the threads are waiting on (#247).
    public func commentsRowTitle(unsent: Int) -> String {
        func count(_ status: ReviewComment.Status) -> Int { comments.filter { $0.comment.status == status }.count }
        let parts: [(Int, String)] = [(count(.asked), "for you"), (count(.replied), "replied"), (count(.agent), "from the agent"), (count(.open), "waiting"),
                                      (comments.filter { $0.comment.awaitsPosting }.count, "to post"), (unsent, "not sent")]
        return "Comments (\(comments.count))" + parts.filter { $0.0 > 0 }.map { " · \($0.0) \($0.1)" }.joined()
    }
    /// The lines a context excerpt shows at the shown head, nil when its code changed
    /// after the guide was written (the page then shows the quoted text without line numbers).
    public func contextRange(_ context: ReviewContext) -> ClosedRange<Int>? {
        guard let lines = source.contents[context.file] else { return nil }
        let anchor = ReviewAnchor(file: context.file, side: "new", start: context.start, end: context.end, head: "", lines: context.lines)
        return ReviewGuides.reanchor(anchor, diff: ReviewDiff(), headLines: { $0 == context.file ? lines : nil })
    }
    /// Which of a step's context excerpts shows each line comment (#205), by comment ID.
    /// A comment written in an excerpt stays in it (the same one while it still holds
    /// the comment's lines, else another that does). A comment on the step in a file the
    /// step doesn't change shows in the first excerpt holding its lines, since the step
    /// has no diff of that file; otherwise it stays in the diff.
    public func contextPlacements(step id: String) -> [String: Int] {
        guard let index = steps.firstIndex(where: { $0.step.id == id }) else { return [:] }
        let excerpts = steps[index].step.context
        guard !excerpts.isEmpty else { return [:] }
        let ranges = excerpts.map(contextRange)
        let changes = Set(source.diff.files.filter { $0.units.contains { assignment.owners[$0]?.contains { $0.step == index } == true } }.map(\.path))
        var placed: [String: Int] = [:]
        for t in comments where t.comment.stepID == id && !t.outdated && t.comment.anchor?.side == "new" {
            guard let path = t.path, let range = t.range else { continue }
            let holding = excerpts.indices.filter { excerpts[$0].file == path && ranges[$0].map { $0.contains(range.lowerBound) && $0.contains(range.upperBound) } == true }
            guard let first = holding.first else { continue }
            if let chosen = t.comment.context { placed[t.comment.id] = holding.contains(chosen) ? chosen : first }
            else if !changes.contains(path) { placed[t.comment.id] = first }
        }
        return placed
    }
    /// Where a thread is, as the sidebar's list says it (#204): the whole step, the summary,
    /// a file's lines, or the file it was on when its lines have changed since.
    public func place(of thread: PlacedComment) -> String {
        guard let anchor = thread.comment.anchor else { return thread.comment.isOnSummary ? "Summary" : "Whole step" }
        if anchor.isText {
            guard !thread.outdated, let range = thread.range else { return "Text (outdated)" }
            return "Text " + (range.lowerBound == range.upperBound ? "line \(range.lowerBound)" : "lines \(range.lowerBound)–\(range.upperBound)")
        }
        let name = ((thread.path ?? anchor.file) as NSString).lastPathComponent
        if readingCheckout { return name + " " + anchor.lineLabel }
        guard !thread.outdated, let range = thread.range else { return name + " (outdated)" }
        return name + ":" + (range.lowerBound == range.upperBound ? "\(range.lowerBound)" : "\(range.lowerBound)–\(range.upperBound)") + (anchor.side == "old" ? " (removed)" : "")
    }
    /// Why a file shows collapsed, when it does: a well-known generated file, or
    /// every one of `units` (its units in the view) collapsed by the guide.
    public func collapse(_ file: ReviewDiffFile, units: [Int]) -> ReviewCollapsing.Reason? {
        if let reason = ReviewCollapsing.automatic(file.path) { return .init(text: reason, byAgent: false) }
        guard !units.isEmpty, units.allSatisfy({ collapsedUnits[$0] != nil }) else { return nil }
        var reasons: [String] = []
        for unit in units { if let text = collapsedUnits[unit], !text.isEmpty, !reasons.contains(text) { reasons.append(text) } }
        return .init(text: reasons.joined(separator: "; "), byAgent: true)
    }
    /// What ] and [ walk through (round 2): Summary, each step, then Unassigned when it has anything.
    public var keyOrder: [ReviewView] {
        [.summary] + steps.map { .step($0.step.id) } + (source.error == nil && (!assignment.unassigned.isEmpty || uncommittedFileCount > 0) ? [.unassigned] : [])
    }
    /// The step holding a changed row's line, or nil when unassigned.
    public func step(of row: ReviewRow) -> Int? {
        guard let unit = row.unit else { return nil }
        return assignment.step(of: unit, line: row.unitLine)
    }
    /// The step a new line comment belongs to (#304), `shown` being the step whose page
    /// it is written on. A step's page also shows the other steps' changed lines in its
    /// files, tagged with their step, and takes comments on them. Changed lines belong
    /// to the step holding them: the shown one when it holds any, else the first that
    /// does. Unchanged or unassigned lines belong to the shown step.
    public func lineCommentStep(shown: String?, path: String, side: String, range: ClosedRange<Int>) -> String? {
        var holding: [Int] = []
        if let file = source.diff.files.first(where: { side == "old" ? ($0.oldPath ?? $0.path) == path || $0.path == path : $0.path == path }) {
            for row in file.rows(newLines: nil) where side == "old" ? row.kind == .removed && row.oldLine.map(range.contains) == true : row.kind == .added && row.newLine.map(range.contains) == true {
                guard let unit = row.unit else { continue }
                for step in assignment.steps(of: unit, line: row.unitLine) where !holding.contains(step) { holding.append(step) }
            }
        }
        if let shown, let index = steps.firstIndex(where: { $0.step.id == shown }), holding.contains(index) { return shown }
        return holding.first.map { steps[$0].step.id } ?? shown
    }
}

/// Changes the page shows collapsed until the reviewer opens them (#188 round 4):
/// files a tool generates or that are vendored, and what the guide marks.
public enum ReviewCollapsing {
    public struct Reason: Equatable, Sendable {
        public var text: String
        public var byAgent: Bool
        /// "lock file · collapsed by ymux", "generated code · collapsed by the lead".
        public var label: String { byAgent ? (text.isEmpty ? "collapsed by the lead" : text + " · collapsed by the lead") : text + " · collapsed by ymux" }
    }
    static let lockFiles: Set<String> = ["package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Package.resolved", "Cargo.lock", "go.sum", "poetry.lock", "Gemfile.lock", "composer.lock"]
    static let vendored: Set<String> = ["vendor", "Vendor", "third_party", "third-party", "ThirdParty", "node_modules"]

    /// Why ymux collapses a file by itself, or nil.
    public static func automatic(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return nil }
        if lockFiles.contains(name) { return "lock file" }
        let lower = name.lowercased()
        if lower.hasSuffix(".min.js") || lower.hasSuffix(".min.css") { return "minified" }
        if lower.hasSuffix(".pb.go") { return "generated code" }
        if parts.dropLast().contains(where: vendored.contains) { return "vendored code" }
        return nil
    }

    /// Files shown collapsed wherever they appear: generated ones, and those
    /// whose every unit the guide collapses (matched by unit key, so after the
    /// code moves on some may be highlighted after all).
    public static func collapsedFiles(_ version: ReviewGuideVersion, diff: ReviewDiff) -> Set<String> {
        var units: Set<String> = []
        for step in version.steps {
            for item in step.collapsed ?? [] { units.formUnion(item.all == true ? step.refs.map(\.unit) : item.units) }
        }
        return Set(diff.files.filter { file in
            automatic(file.path) != nil || (!file.units.isEmpty && file.units.allSatisfy { diff.unit($0).map { units.contains($0.key) } ?? false })
        }.map(\.path))
    }
}
