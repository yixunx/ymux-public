import Foundation

/// What the Review tab's content pane shows (#188).
public enum ReviewView: Hashable, Sendable {
    case summary, step(String), unassigned, all, comments
}

/// Code the reviewer unfolded: whole files, gaps between shown lines and long sections.
public struct ReviewExpansion: Equatable, Sendable {
    public var wholeFiles: Set<String> = []
    public var gaps: Set<String> = []
    public var unfolded: Set<String> = []
    /// Collapsed changes the reviewer opened (round 4): "file:<path>" and
    /// "ufile:<path>" for files (committed, uncommitted), "unit:<n>" for units.
    public var expanded: Set<String> = []
    /// Lines a link to code opened (R4-9), by "c:<path>" (committed) or "u:<path>":
    /// shown whatever folds them, gaps, long sections and collapsed units alike.
    public var targets: [String: ClosedRange<Int>] = [:]
    public init() {}
}

/// A comment being written in the page (#188 round 2): an inline box under its
/// lines, under the step's explanation or at the end of a thread. Its text lives
/// in the page while the reviewer types; the app keeps a copy for re-renders.
public struct ReviewDraft: Identifiable, Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        case lines(path: String, side: String, start: Int, end: Int)
        case step(String)
        /// A comment on the guide's summary (#203).
        case summary
        /// Lines `start`–`end` of a content step's Markdown source (#417).
        case text(step: String, start: Int, end: Int)
        /// A reply in the thread of this comment ID.
        case reply(String)
        /// New text for this comment ID, which waits to be posted (#285).
        case edit(String)
    }
    public var id = UUID().uuidString
    public var target: Target
    /// The guide and version it was started on; it is shown and sent only there
    /// (review R23-2: a goal can have a guide per checkout, all at version 1).
    public let guideID: String
    /// The step a line comment belongs to.
    public var stepID: String?
    /// The step's context excerpt it was started in (#205): it is shown and kept there.
    public var context: Int?
    public var version: Int
    public var anchor: ReviewAnchor?
    public var title: String
    /// The code around the lines, shown in the draft; the lead gets their place instead.
    public var excerpt: String
    public var error: String?
    public var posting = false
    /// Saved for the reviewer to post later instead of sent to the lead (#212); not for replies.
    public var keep = false
    public init(guideID: String, target: Target, stepID: String? = nil, version: Int, anchor: ReviewAnchor? = nil, title: String, excerpt: String) {
        self.guideID = guideID; self.target = target; self.stepID = stepID; self.version = version; self.anchor = anchor; self.title = title; self.excerpt = excerpt
    }
    /// Whether it belongs on this guide's page at this version: line and step
    /// comments on their own version, replies on any version showing their thread.
    public func belongs(to guide: ReviewGuide, version shown: Int) -> Bool {
        guard guideID == guide.id else { return false }
        if case .reply(let comment) = target { return guide.comment(comment) != nil }
        if case .edit(let comment) = target { return guide.comment(comment) != nil }
        return version == shown
    }
    public var action: String { if case .reply = target { return "Reply" }; return keep || isEdit ? "Save" : "Comment" }
    public var isReply: Bool { if case .reply = target { return true }; return false }
    public var isEdit: Bool { if case .edit = target { return true }; return false }
    /// A reply or an edit: it sits in its thread and shows on any version that shows the thread.
    public var inThread: Bool { isReply || isEdit }
}

/// Where a goal's Review tab opens when the reviewer comes back to it from
/// another goal or tab (#233). While the page is in front, a new version waits
/// behind **Show vN** (#194); coming back is a natural break, so the page moves
/// to the latest version, on the same step when that version has it.
public enum ReviewReturn {
    /// The version and view to show instead, or nil to stay. It stays when it
    /// already shows the latest, and while a line, step or summary comment box is
    /// open on the shown version: those show only on their own version, so moving
    /// would hide the reviewer's unsent text.
    public static func place(_ guide: ReviewGuide, shown: Int?, view: ReviewView, drafts: [ReviewDraft]) -> (version: Int, view: ReviewView)? {
        guard let shown, let latest = guide.latest, latest.number != shown else { return nil }
        if drafts.contains(where: { !$0.inThread && $0.guideID == guide.id && $0.version == shown }) { return nil }
        if case .step(let id) = view, latest.step(id) == nil { return (latest.number, .summary) }
        return (latest.number, view)
    }
}

/// The side-by-side diff (#308): which of a file's rows share a line, the old code on
/// the left and the new on the right.
public enum ReviewSplit {
    /// One line of the side-by-side table: the row on each side, as an index into the rows given.
    public struct Line: Equatable, Sendable {
        public var old: Int?
        public var new: Int?
        public init(old: Int?, new: Int?) { self.old = old; self.new = new }
    }
    /// An unchanged row is both sides of its line. In each block of changes (consecutive
    /// changed rows of one hunk, its removed rows before its added ones) the first removed
    /// row sits beside the first added row, and so on; the longer side's extra rows face a
    /// blank. A pure addition has only right sides, a pure removal only left ones.
    public static func lines(_ rows: ArraySlice<ReviewRow>) -> [Line] {
        var lines: [Line] = []
        var i = rows.startIndex
        while i < rows.endIndex {
            if rows[i].kind == .context { lines.append(Line(old: i, new: i)); i += 1; continue }
            var removed: [Int] = [], added: [Int] = [], j = i
            while j < rows.endIndex, rows[j].kind != .context, rows[j].hunk == rows[i].hunk {
                // A removed row after added ones starts the next block.
                if rows[j].kind == .removed { if !added.isEmpty { break }; removed.append(j) } else { added.append(j) }
                j += 1
            }
            for k in 0..<max(removed.count, added.count) {
                lines.append(Line(old: k < removed.count ? removed[k] : nil, new: k < added.count ? added[k] : nil))
            }
            i = j
        }
        return lines
    }
    /// The narrowest page, in points, that shows a side-by-side diff: each side then has
    /// room for about 40 characters of code. A narrower page shows the unified diff.
    public static func minimumWidth(fontSize: Double) -> Double { fontSize * 54 }
}

/// The Review tab's HTML (#188). Page JavaScript is off; links use the
/// `ymux-review:` scheme and the app handles them. All code and text is escaped.
public enum ReviewPage {
    public static let contextLines = 3
    /// Diffs show side by side (#308) while this renders a page.
    @TaskLocal static var split = false
    /// A section with more rows than this shows the first `foldedRows` and a link for the rest.
    public static let foldThreshold = 1500
    public static let foldedRows = 400

    public struct InlineEdit: Equatable {
        public var id, section, path: String
        public var sourceLines, diskLines: ClosedRange<Int>
        public var caret: Int
        public var text: String
        public var busy, conflict: Bool
        public var problem: String?

        public init(id: String, section: String, path: String, sourceLines: ClosedRange<Int>, diskLines: ClosedRange<Int>,
                    caret: Int, text: String, busy: Bool, conflict: Bool, problem: String?) {
            self.id = id; self.section = section; self.path = path; self.sourceLines = sourceLines; self.diskLines = diskLines
            self.caret = caret; self.text = text; self.busy = busy; self.conflict = conflict; self.problem = problem
        }
    }

    /// Drafts and their text for one render.
    /// The shortcuts the page's text names, as the app has them now; nil for one with no keys (#519).
    public struct Keys: Equatable, Sendable {
        public var send: String?, commentMode: String?
        public init(send: String? = ShortcutAction.send.defaultCombo?.display, commentMode: String? = ShortcutAction.reviewCommentMode.defaultCombo?.display) {
            self.send = send; self.commentMode = commentMode
        }
    }
    struct Drafts {
        var items: [ReviewDraft] = []
        var texts: [String: String] = [:]
        var inlineEdit: InlineEdit? = nil
        var editedPaths: Set<String> = []
        var keys = Keys()
        func lines(_ path: String) -> [ReviewDraft] { items.filter { if case .lines(path, _, _, _) = $0.target { return true } else { return false } } }
        /// Line comments started in a step's context excerpt (#205).
        func context(_ k: Int, step: String) -> [ReviewDraft] { items.filter { $0.context == k && $0.stepID == step } }
        func step(_ id: String) -> ReviewDraft? { items.first { $0.target == .step(id) } }
        /// Comment boxes on a content step's text (#417).
        func text(_ step: String) -> [ReviewDraft] { items.filter { if case .text(step, _, _) = $0.target { return true } else { return false } } }
        func reply(_ id: String) -> ReviewDraft? { items.first { $0.target == .reply(id) } }
        func edit(_ id: String) -> ReviewDraft? { items.first { $0.target == .edit(id) } }
        var summary: ReviewDraft? { items.first { $0.target == .summary } }
    }

    /// `sideBySide`: the changed files' diffs in two columns (#308). Context excerpts and a
    /// reply's commit stay in one: they're unchanged code, or small inside a thread.
    public static func html(_ p: ReviewPresentation, view: ReviewView, expansion: ReviewExpansion, theme: WorkspaceTheme = .classic, fontSize: Double = 15,
                            drafts: [ReviewDraft] = [], texts: [String: String] = [:], sideBySide: Bool = false, inlineEdit: InlineEdit? = nil,
                            editedPaths: Set<String> = [], keys: Keys = Keys()) -> String {
        let d = Drafts(items: drafts.filter { $0.belongs(to: p.guide, version: p.version.number) }, texts: texts, inlineEdit: inlineEdit, editedPaths: editedPaths, keys: keys)
        // `path:line` in the agent's text and the reviewer's links to the code (round 4).
        let body = $split.withValue(sideBySide) { LedgerMarkdown.$codeLinks.withValue(codeLinks(p)) { content(p, view: view, expansion: expansion, drafts: d) } }
        // Pictures only from the guide's stored media (round 4) and the goal's
        // pasted attachments (#256), never remote ones.
        // On macOS WebKit, spellcheck also controls automatic text substitutions.
        return LedgerMarkdown.document("<main id=\"review\" spellcheck=\"false\">" + body + "</main>", theme: theme, fontSize: fontSize, style: style(theme),
                                       sources: "img-src \(ReviewMedia.scheme): ymux-asset:; media-src \(ReviewMedia.scheme):")
    }
    static func content(_ p: ReviewPresentation, view: ReviewView, expansion: ReviewExpansion, drafts d: Drafts) -> String {
        let error = checkoutError(p)
        switch view {
        case .summary: return error + summary(p, d, expansion)
        case .step(let id): return p.stepState(id).map { step($0, p, expansion, d) } ?? "<p class=\"muted\">This step isn't in version \(p.version.number).</p>"
        case .unassigned:
            return p.hasDiff ? unassigned(p, expansion, d) : "<h2>Unassigned changes</h2>" + (p.readingCheckout ? readingDiff : error)
        case .all:
            return p.hasDiff ? allFiles(p, expansion, d) : "<h2>All files</h2>" + (p.readingCheckout ? readingDiff : error)
        case .comments: return error + comments(p, d, expansion)
        }
    }

    private static let readingDiff = "<p class=\"muted checking\" role=\"status\">Reading diff…</p>"

    private static func checkoutError(_ p: ReviewPresentation) -> String {
        p.source.error.map { "<div class=\"error\">ymux couldn't read this checkout: \(esc($0))</div>" } ?? ""
    }

    // MARK: Links to code

    /// Links in the page's Markdown that point at the checkout's code (round 4):
    /// `path:120`, `path:120-130` or `path#L120` in a code span, and Markdown
    /// links to such a target (or to a changed file). They open the lines on the
    /// page, or in an editor when the file isn't in the diff.
    static func codeLinks(_ p: ReviewPresentation) -> LedgerMarkdown.CodeLinks {
        .init(link: { target in codeTarget(target, p, needsLine: false).map(gotoLink) }, code: { text in codeTarget(text, p, needsLine: true).map(gotoLink) },
              media: ReviewMedia.html)
    }
    static func gotoLink(_ target: (path: String, start: Int, end: Int)) -> String {
        "ymux-review://goto?" + [("path", target.path), ("line", String(target.start)), ("end", String(target.end))].map { name, value in
            name + "=" + (value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~/"))) ?? "")
        }.joined(separator: "&")
    }
    /// The file and lines a reference names, when it is a file of the checkout:
    /// a relative path or one under the checkout's folder, never another scheme
    /// or a path that leaves the checkout. A bare file name matches a changed
    /// file of that name when only one has it.
    public static func codeTarget(_ text: String, _ p: ReviewPresentation, needsLine: Bool) -> (path: String, start: Int, end: Int)? {
        guard p.hasDiff else { return nil }
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.count <= 1024, !text.contains("://"), !text.hasPrefix("-"), !text.hasPrefix("~"),
              !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else { return nil }
        var path = text, start: Int?, end: Int?
        let forms = [#"^(.+?)#L(\d+)(?:-L?(\d+))?$"#, #"^(.+?):(\d+)(?:[-–](\d+))?(?::\d+)?$"#]
        for form in forms {
            guard let match = try? NSRegularExpression(pattern: form).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            func group(_ i: Int) -> String? { Range(match.range(at: i), in: text).map { String(text[$0]) } }
            path = group(1)!; start = group(2).flatMap { Int($0) }; end = group(3).flatMap { Int($0) }
            break
        }
        if start == nil, needsLine { return nil }
        let first = start ?? 1, last = max(first, end ?? first)
        guard first >= 1, last <= 10_000_000 else { return nil }
        if path.hasPrefix("./") { path.removeFirst(2) }
        let root = p.source.worktree.hasSuffix("/") ? p.source.worktree : p.source.worktree + "/"
        if path.hasPrefix("/") { guard path.hasPrefix(root) else { return nil }; path.removeFirst(root.count) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        let changed = p.source.diff.files.map(\.path) + (p.source.uncommitted?.files.map(\.path) ?? [])
        if changed.contains(path) || p.source.contents[path] != nil { return (path, first, last) }
        if !path.contains("/") {
            let named = Set(changed.filter { $0.split(separator: "/").last.map(String.init) == path })
            if named.count == 1 { return (named.first!, first, last) }
            if !named.isEmpty { return nil }
        }
        // Elsewhere in the checkout: opens in an editor. A line is needed, so a
        // stray `name:3` in prose doesn't become a link to a file it happens to match.
        guard start != nil, ExternalEditor.containedFile(path, in: p.source.worktree) != nil else { return nil }
        return (path, first, last)
    }

    // MARK: Views

    static func summary(_ p: ReviewPresentation, _ drafts: Drafts = Drafts(), _ expansion: ReviewExpansion = ReviewExpansion()) -> String {
        let v = p.version
        var html = "<h2>Summary</h2>"
        html += "<div class=\"meta\">Guide version \(v.number) by " + esc(p.author(v.authorID, stored: v.authorName)) + " · " + esc(v.createdAt.formatted(date: .abbreviated, time: .shortened))
        html += "<br>base <code>\(short(v.base))</code>" + (v.baseRef.map { " (" + esc($0) + ")" } ?? "") + " … head <code>\(short(v.head))</code>" + (v.branch.map { " (" + esc($0) + ")" } ?? "")
        if p.hasDiff { html += " · \(p.source.diff.files.count) files, " + lineCounts(p) }
        if p.readingCheckout { html += " · <span role=\"status\">Reading diff…</span>" }
        html += "</div>"
        html += viewedControl(id: "summary", viewed: p.summaryViewed, next: p.steps.first?.step.id)
        html += "<div class=\"md\">" + LedgerMarkdown.render(v.summary) + "</div>"
        if let diagram = v.diagram, !diagram.nodes.isEmpty { html += diagramFigure(diagram, p) }
        html += "<h3>Least certain</h3><div class=\"md\">" + (v.leastCertain.isEmpty ? "<p class=\"muted\">The agent didn't say.</p>" : LedgerMarkdown.render(v.leastCertain)) + "</div>"
        html += "<h3>Not verified</h3><div class=\"md\">" + (v.notVerified.isEmpty ? "<p class=\"muted\">The agent didn't say.</p>" : LedgerMarkdown.render(v.notVerified)) + "</div>"
        // Questions about the change as a whole (#203), like a step's comments.
        let draft = drafts.summary
        html += "<div class=\"stepcomments\">"
        if let draft { html += composer(draft, drafts) }
        html += p.comments.filter { $0.comment.isOnSummary }.map { thread($0, p, location: false, drafts, expansion: expansion) }.joined()
        if draft == nil { html += "<a class=\"button\" href=\"\(link("summarycomment", [:]))\">Comment on the summary</a>" }
        html += "</div>"
        html += "<h3>Steps</h3><ol class=\"steps\">"
        for s in p.steps {
            // A content step (#417) has no lines of code.
            var badges: [String] = []
            if s.step.isContent { badges.append("text") }
            else if p.hasDiff { badges.append("\(s.lineCount) lines") }
            if s.viewed { badges.append("viewed") } else if s.changed { badges.append("changed since viewed") }
            if s.openComments > 0 { badges.append("\(s.openComments) open comment\(s.openComments == 1 ? "" : "s")") }
            html += "<li><a href=\"\(link("view", ["step": s.step.id]))\">" + esc(s.step.title) + "</a> <span class=\"muted\">" + badges.joined(separator: " · ") + "</span></li>"
        }
        html += "</ol>"
        if p.source.error == nil, !p.assignment.unassigned.isEmpty || p.uncommittedFileCount > 0 {
            html += "<p><a href=\"\(link("view", ["name": "unassigned"]))\">Unassigned changes</a>: " + unassignedDescription(p) + "</p>"
        }
        if !v.warnings.isEmpty {
            html += "<h3>ymux's checks</h3><p class=\"muted\">ymux returned these warnings to the agent when it saved this version:</p><ul class=\"warnings\">" + v.warnings.map { "<li>" + esc($0) + "</li>" }.joined() + "</ul>"
        }
        if p.guide.versions.count > 1 {
            html += "<h3>Versions</h3><ul class=\"versions\">"
            for version in p.guide.versions.reversed() {
                let label = "Version \(version.number)" + (version.revises.map { " (revises \($0))" } ?? " (written from scratch)") + " · head " + short(version.head) + " · " + version.createdAt.formatted(date: .abbreviated, time: .shortened)
                html += "<li>" + (version.number == v.number ? "<strong>\(esc(label))</strong> (shown)" : "<a href=\"\(link("version", ["n": String(version.number)]))\">\(esc(label))</a>") + "</li>"
            }
            html += "</ul>"
        }
        return html
    }

    /// The agent's diagram, drawn by ymux, with a legend for the kinds it uses.
    static func diagramFigure(_ diagram: ReviewDiagram, _ p: ReviewPresentation) -> String {
        var html = "<figure class=\"diagram\"><div class=\"rd-wrap\">" + diagram.svg(step: { p.version.stepNumber($0) }, link: { link("view", ["step": $0]) }, escape: esc) + "</div>"
        var caption = ReviewDiagram.kinds.filter { kind in diagram.nodes.contains { $0.kind == kind.name } }.map { "<span class=\"rd-key rd-\($0.name)\"></span>" + esc($0.legend) }
        if diagram.nodes.contains(where: { $0.stepID.flatMap(p.version.stepNumber) != nil }) { caption.append("Click a component with a step number to open that step.") }
        if !caption.isEmpty { html += "<figcaption>" + caption.joined(separator: " &nbsp; ") + "</figcaption>" }
        return html + "</figure>"
    }

    static func step(_ s: ReviewPresentation.StepState, _ p: ReviewPresentation, _ expansion: ReviewExpansion, _ drafts: Drafts = Drafts()) -> String {
        let index = s.number - 1
        var html = "<div class=\"kicker\">Step \(s.number) of \(p.steps.count)" + (s.changed ? " · <span class=\"changed\">changed since you viewed it</span>" : "") + "</div><h2>" + esc(s.step.title) + "</h2>"
        if let note = s.step.revisionNote {
            // Agents sometimes start the note with the label themselves.
            let text = note.range(of: #"^\s*revised\s*[:：]\s*"#, options: [.regularExpression, .caseInsensitive]).map { String(note[$0.upperBound...]) } ?? note
            html += "<div class=\"revision\"><strong>Revised:</strong> " + LedgerMarkdown.inline(text) + "</div>"
        }
        html += s.step.isContent ? contentText(s, p, expansion, drafts) : "<div class=\"md\">" + LedgerMarkdown.render(s.step.explanation) + "</div>"
        if let diagram = s.step.diagram, !diagram.nodes.isEmpty { html += diagramFigure(diagram, p) }
        if s.lost > 0, p.source.isLatest {
            html += "<div class=\"note\">\(s.lost) of this step's changes were changed or removed after version \(p.version.number) was written; any new lines are under <a href=\"\(link("view", ["name": "unassigned"]))\">Unassigned</a>.</div>"
        }
        let stepComments = p.comments.filter { $0.comment.stepID == s.step.id && $0.comment.anchor == nil }
        let outdated = p.comments.filter { $0.comment.stepID == s.step.id && $0.outdated }
        let draft = drafts.step(s.step.id)
        html += "<div class=\"stepcomments\">"
        if let draft { html += composer(draft, drafts) }
        html += stepComments.map { thread($0, p, location: false, drafts, expansion: expansion) }.joined()
        if draft == nil { html += "<a class=\"button\" href=\"\(link("stepcomment", ["step": s.step.id]))\">Comment on this step</a>" }
        html += "</div>"
        if !outdated.isEmpty {
            // Collapsed (round 4): they took much of each page. The page remembers one opened.
            html += "<details class=\"outdated\" id=\"outdated-\(esc(s.step.id))\"><summary>Outdated comments (\(outdated.count))</summary>"
            html += "<p class=\"muted\">The lines these comments were on changed, so they no longer have a place in the code.</p>" + outdated.map { thread($0, p, location: true, drafts, expansion: expansion) }.joined() + "</details>"
        }
        if !s.step.isContent && p.readingCheckout { html += readingDiff }
        html += checkoutError(p)
        // Threads and comment boxes of the step's context excerpts show there, not in the diff (#205).
        let excerpts = p.contextPlacements(step: s.step.id)
        var diffDrafts = drafts
        diffDrafts.items.removeAll { $0.context != nil && $0.stepID == s.step.id }
        // The step's changed lines, file by file, with other steps' lines dimmed.
        for (f, file) in p.source.diff.files.enumerated() {
            let mine = file.units.filter { p.assignment.owners[$0]?.contains { $0.step == index } == true }
            guard !mine.isEmpty else { continue }
            let collapse = p.collapse(file, units: mine), header = fileFold("file:" + file.path, auto: collapse, expansion)
            if header.collapsed { html += collapsedFile(p, file: file, key: "c\(f)", fold: header); continue }
            html += section(p, file: file, key: "c\(f)", rows: file.rows(newLines: p.source.contents[file.path]), committed: true, expansion: expansion, view: "s" + s.step.id,
                            focus: { p.step(of: $0) == index && $0.kind != .context },
                            tag: { row in
                                guard row.kind != .context, let owner = p.step(of: row) else { return row.kind == .context ? nil : ("unassigned", link("view", ["name": "unassigned"]), true) }
                                return owner == index ? nil : ("step \(owner + 1)", link("view", ["step": p.steps[owner].step.id]), true)
                            },
                            comments: p.comments.filter { $0.path == file.path && !$0.outdated && $0.comment.anchor != nil && excerpts[$0.comment.id] == nil && ($0.comment.stepID == s.step.id || $0.comment.stepID == nil) },
                            drafts: diffDrafts, header: header, fold: collapse == nil ? fold(p, expansion) : { _ in nil })
            if drafts.editedPaths.contains(file.path) { html += uncommittedSections(p, expansion, drafts, path: file.path) }
        }
        for (k, context) in s.step.context.enumerated() {
            html += contextSection(context, p, highlighted: p.source.highlights.contexts[s.step.id].flatMap { $0.indices.contains(k) ? $0[k] : nil },
                                   excerpt: k, step: s.step.id, comments: p.comments.filter { excerpts[$0.comment.id] == k }, drafts: drafts, expansion: expansion)
        }
        let next = index + 1 < p.steps.count ? p.steps[index + 1].step.id : nil
        if s.canMarkViewed {
            html += "<div class=\"footer\">" + viewedControl(id: s.step.id, viewed: s.viewed, next: next) + "</div>"
        }
        return html
    }

    /// A content step's Markdown (#417), block by block, each with a link that comments on its
    /// source lines (selecting several and pressing C works too). The threads and boxes on
    /// those lines follow the block that ends them.
    static func contentText(_ s: ReviewPresentation.StepState, _ p: ReviewPresentation, _ expansion: ReviewExpansion, _ drafts: Drafts) -> String {
        let id = s.step.id
        var threads = p.comments.filter { $0.comment.stepID == id && $0.comment.anchor?.isText == true && !$0.outdated && $0.range != nil }.sorted { $0.range!.lowerBound < $1.range!.lowerBound }
        var boxes = drafts.text(id)
        func end(_ draft: ReviewDraft) -> Int { if case .text(_, _, let end) = draft.target { return end }; return 0 }
        let codeLinks = LedgerMarkdown.codeLinks
        let blocks = LedgerMarkdown.SourceBlocks(open: { range in
            "<a class=\"tl\" href=\"\(link("text", ["step": id, "s": String(range.lowerBound), "e": String(range.upperBound)]))\" title=\"Comment on these lines (to comment on several blocks, select them and press C)\">+</a>"
        }, after: { range in
            var html = ""
            for draft in boxes where range.contains(end(draft)) { html += composer(draft, drafts) }
            for t in threads where range.contains(t.range!.upperBound) {
                html += LedgerMarkdown.$codeLinks.withValue(codeLinks) { thread(t, p, location: false, drafts, expansion: expansion) }
            }
            threads.removeAll { range.contains($0.range!.upperBound) }; boxes.removeAll { range.contains(end($0)) }
            return html.isEmpty ? "" : "<div class=\"tthreads\">" + html + "</div>"
        })
        let markdown: String
        if s.step.isPullRequestDescription == true {
            let untrusted = LedgerMarkdown.CodeLinks(link: { _ in nil }, code: { _ in nil }, media: { target, alt in
                LedgerMarkdown.escape("![\(alt)](\(target))")
            })
            markdown = LedgerMarkdown.$codeLinks.withValue(untrusted) { LedgerMarkdown.render(s.step.explanation, blocks: blocks) }
        } else {
            markdown = LedgerMarkdown.render(s.step.explanation, blocks: blocks)
        }
        var html = "<div class=\"md text\" data-step=\"\(esc(id))\">" + markdown + "</div>"
        // Any left over (between blocks) follow the text.
        html += boxes.map { composer($0, drafts) }.joined() + threads.map { thread($0, p, location: false, drafts, expansion: expansion) }.joined()
        return html
    }

    static func unassigned(_ p: ReviewPresentation, _ expansion: ReviewExpansion, _ drafts: Drafts = Drafts()) -> String {
        var html = "<h2>Unassigned changes</h2>"
        let unassigned = Set(p.assignment.unassigned)
        // Until the working-tree scan ends (#291), its uncommitted changes aren't known yet.
        let checking = p.checkingWorkingTree && p.listsUncommitted ? "<p class=\"muted checking\">Checking for uncommitted changes…</p>" : ""
        if unassigned.isEmpty && p.uncommittedFileCount == 0 {
            return html + (checking.isEmpty ? "<p class=\"muted\">Nothing is unassigned: every changed line is in a step.</p>" : "<p class=\"muted\">Every committed line is in a step.</p>" + checking)
        }
        if !unassigned.isEmpty {
            html += "<p class=\"muted\">" + (p.drifted ? "Committed after guide version \(p.version.number) was written (head \(short(p.version.head)) → \(short(p.source.head))), or changed since: these lines are in no step yet." : "These committed lines are in no step.") + "</p>"
            for (f, file) in p.source.diff.files.enumerated() where file.units.contains(where: unassigned.contains) {
                let header = fileFold("file:" + file.path, auto: p.collapse(file, units: []), expansion)
                if header.collapsed { html += collapsedFile(p, file: file, key: "c\(f)", fold: header); continue }
                html += section(p, file: file, key: "c\(f)", rows: file.rows(newLines: p.source.contents[file.path]), committed: true, expansion: expansion, view: "u",
                                focus: { $0.unit.map(unassigned.contains) ?? false },
                                tag: { row in
                                    guard row.kind != .context else { return nil }
                                    if let owner = p.step(of: row) { return ("step \(owner + 1)", link("view", ["step": p.steps[owner].step.id]), true) }
                                    return nil
                                },
                                comments: p.comments.filter { $0.path == file.path && !$0.outdated && $0.comment.anchor != nil }, drafts: drafts,
                                header: header)
            }
        }
        html += checking + uncommittedSections(p, expansion, drafts)
        return html
    }

    /// The diff's line counts (#448): "+184 −26", or code and tests apart with the total on hover.
    static func lineCounts(_ p: ReviewPresentation) -> String {
        "<span class=\"linecounts\" title=\"" + esc(p.lineSplit.detail + " " + ReviewLineSplit.method) + "\">" + esc(p.lineSplit.text) + "</span>"
    }

    static func allFiles(_ p: ReviewPresentation, _ expansion: ReviewExpansion, _ drafts: Drafts = Drafts()) -> String {
        var html = "<h2>All files</h2><p class=\"muted\">The full diff from base <code>\(short(p.version.base))</code> to head <code>\(short(p.source.head))</code>: \(p.source.diff.files.count) files, " + lineCounts(p) + ". Each changed line is labeled with its step.</p>"
        if p.source.diff.files.isEmpty { html += "<p class=\"muted\">No committed changes.</p>" }
        html += "<ul class=\"filelist\">" + p.source.diff.files.enumerated().map { f, file in "<li><a href=\"#file-c\(f)\">" + esc(file.displayPath) + " <span class=\"muted\">" + esc(p.lineSplit.fileText(f) ?? "+\(file.addedCount) −\(file.removedCount)") + "</span></a></li>" }.joined() + "</ul>"
        for (f, file) in p.source.diff.files.enumerated() {
            let collapse = p.collapse(file, units: file.units), header = fileFold("file:" + file.path, auto: collapse, expansion)
            if header.collapsed { html += collapsedFile(p, file: file, key: "c\(f)", fold: header); continue }
            html += section(p, file: file, key: "c\(f)", rows: file.rows(newLines: p.source.contents[file.path]), committed: true, expansion: expansion, view: "a",
                            focus: { $0.kind != .context },
                            tag: { row in
                                guard row.kind != .context else { return nil }
                                if let owner = p.step(of: row) { return ("step \(owner + 1)", link("view", ["step": p.steps[owner].step.id]), false) }
                                return ("unassigned", link("view", ["name": "unassigned"]), false)
                            },
                            comments: p.comments.filter { $0.path == file.path && !$0.outdated && $0.comment.anchor != nil }, drafts: drafts,
                            header: header, fold: collapse == nil ? fold(p, expansion) : { _ in nil })
        }
        html += uncommittedSections(p, expansion, drafts)
        return html
    }

    static func uncommittedSections(_ p: ReviewPresentation, _ expansion: ReviewExpansion, _ drafts: Drafts, path: String? = nil) -> String {
        guard let diff = p.source.uncommitted, diff.files.contains(where: { path == nil || $0.path == path }) else { return "" }
        var html = "<h3 class=\"uncommitted\">Uncommitted changes</h3><p class=\"muted\">In the checkout but in no commit, so no guide covers them. Line numbers are in the working folder's files.</p>"
        for (f, file) in diff.files.enumerated() where path == nil || file.path == path {
            let header = fileFold("ufile:" + file.path, auto: ReviewCollapsing.automatic(file.path).map { ReviewCollapsing.Reason(text: $0, byAgent: false) }, expansion)
            if header.collapsed { html += collapsedFile(p, file: file, key: "u\(f)", fold: header, committed: false); continue }
            html += section(p, file: file, key: "u\(f)", rows: file.rows(newLines: p.source.uncommittedContents[file.path]), committed: false, expansion: expansion, view: "uc",
                            focus: { $0.kind != .context }, tag: { $0.kind == .context ? nil : ("uncommitted", nil, false) }, comments: [], drafts: drafts, header: header)
        }
        return html
    }

    static func comments(_ p: ReviewPresentation, _ drafts: Drafts = Drafts(), _ expansion: ReviewExpansion = ReviewExpansion()) -> String {
        var html = "<h2>Comments</h2>"
        // Unsent line and step comments, wherever they were started (replies stay in their threads).
        // Replies and edits (#285) are in their threads.
        let unsent = drafts.items.filter { !$0.inThread }
        if !unsent.isEmpty {
            html += "<h3>Not sent yet · \(unsent.count)</h3>" + unsent.map { composer($0, drafts, location: true) }.joined()
        }
        guard !p.comments.isEmpty else { return html + "<p class=\"muted\">No comments yet. Click a line number, or select lines and press C, to comment on code; use “Comment on this step” for a whole step, or “Comment on the summary” for the change as a whole.</p>" }
        // What's waiting on the reviewer first, and in Replied the latest reply first (#247).
        let order: [ReviewComment.Status] = [.asked, .replied, .agent, .open, .held, .resolved]
        for status in order {
            var items = p.comments.filter { $0.comment.status == status }
            if status == .replied { items.sort { $0.comment.latestReplyAt > $1.comment.latestReplyAt } }
            guard !items.isEmpty else { continue }
            html += "<h3>\(statusLabel(status, heading: true)) · \(items.count)</h3>"
            html += items.map { thread($0, p, location: true, drafts, navigable: true, expansion: expansion) }.joined()
        }
        return html
    }

    /// An inline comment box. Its send button is an ordinary `ymux-review://post`
    /// link and the app reads the text from the page, as ⌘↩ does: a cancelled
    /// form submission left WebKit unable to finish the page's next loads for
    /// many seconds, so the page didn't show the sent comment.
    static func composer(_ draft: ReviewDraft, _ drafts: Drafts, location: Bool = false, original: String? = nil) -> String {
        let text = drafts.texts[draft.id] ?? ""
        var html = "<div class=\"composer\(draft.posting ? " posting" : "")\" id=\"composer-\(esc(draft.id))\">"
        html += "<div class=\"ch\">" + esc(draft.title) + "</div>"
        if location, !draft.excerpt.isEmpty { html += "<pre class=\"quoted\">" + esc(draft.excerpt) + "</pre>" }
        // The newline keeps a leading newline of the text: HTML drops the first one.
        let placeholder = draft.isReply ? "Reply to the lead" : draft.isEdit ? "Write the comment to post" : draft.keep ? "Write a comment to post later" : "Leave a comment for the lead"
        let saved = original.map { " data-original=\"\(esc($0))\"" } ?? ""
        html += "<textarea id=\"draft-\(esc(draft.id))\" rows=\"4\" placeholder=\"\(placeholder)\"\(saved)\(draft.posting ? " readonly" : "")>\n" + esc(text) + "</textarea>"
        if let error = draft.error { html += "<div class=\"cerr\">" + esc(error) + "</div>" }
        html += "<div class=\"ca\">"
        // Whether it goes to the lead, or waits for an agent to post it later (#212).
        if !draft.inThread {
            func choice(_ label: String, keep: Bool, _ title: String) -> String {
                draft.keep == keep ? "<span class=\"on\" aria-current=\"true\">\(label)</span>"
                    : "<a href=\"\(link("keep", ["d": draft.id, "on": keep ? "1" : "0"]))\" title=\"\(title)\">\(label)</a>"
            }
            html += "<span class=\"mode\" role=\"group\" aria-label=\"Where the comment goes\">" + choice("Send to agent", keep: false, "The goal's lead gets it and answers in the thread")
                + choice("Keep to post", keep: true, "Saved here without going to the lead; post your kept comments to the pull request later") + "</span>"
        }
        let saves = drafts.keys.send.map { esc($0) + " \(draft.isEdit || draft.keep ? "saves" : "sends"), " } ?? ""
        html += "<span class=\"muted\">" + (draft.isEdit ? "This is the text that is posted; nothing goes to the lead. \(saves)Esc cancels." : draft.keep ? "Saved here, not sent to the lead. When you're done, post your comments from To post below the steps. \(saves)Esc cancels."
            : "Goes to the goal's lead as a message. \(saves)Esc cancels.") + (draft.inThread ? "" : drafts.keys.commentMode.map { " \(esc($0)) switches." } ?? "") + "</span>"
        // Files go to the goal's discussion assets, as in a discussion reply (#256); pasting works too.
        if !draft.posting { html += "<a class=\"button\" href=\"\(link("attach", ["d": draft.id]))\" title=\"Attach files, or paste images and files into the box\">Attach files</a>" }
        html += "<a class=\"button\" href=\"\(link("cancel", ["d": draft.id]))\">Cancel</a>"
        html += draft.posting ? "<span class=\"send sending\">\(draft.keep || draft.isEdit ? "Saving…" : "Sending…")</span>" : "<a class=\"send\" href=\"\(link("post", ["d": draft.id]))\">\(draft.action)</a>"
        html += "</div><div class=\"ca discard-confirm\" hidden role=\"group\" aria-label=\"Discard this comment?\">"
        html += "<span class=\"muted\">Discard this comment?</span>"
        html += "<a class=\"button discard\" href=\"\(link("cancel", ["d": draft.id]))\">Discard</a>"
        html += "<a class=\"button keep-editing\" href=\"#\">Keep editing</a>"
        return html + "</div></div>"
    }

    // MARK: Pieces

    /// One file's rows. Rows where `focus` is true, rows under comments, and
    /// `contextLines` around them are shown; the rest fold into links that show
    /// them. `tag` labels a row (dimmed when its third value is true).
    static func section(_ p: ReviewPresentation, file: ReviewDiffFile, key: String, rows: [ReviewRow], committed: Bool, expansion: ReviewExpansion, view: String,
                        focus: (ReviewRow) -> Bool, tag: (ReviewRow) -> (text: String, link: String?, dim: Bool)?, comments: [ReviewPresentation.PlacedComment],
                        drafts: Drafts = Drafts(), header: FileFold? = nil,
                        fold: (Int) -> (reason: String, open: Bool)? = { _ in nil }) -> String {
        // A file ymux or the lead collapsed and the reviewer opened is what `e` collapses again (round 4).
        let again = header?.reason != nil ? header?.toggle : nil
        var html = "<section class=\"file\" id=\"file-\(key)\"" + (again.map { " data-collapse=\"\($0)\"" } ?? "") + "><div class=\"fh\">"
        if let header { html += "<a class=\"tog\" href=\"\(header.toggle)\" title=\"\(esc("Collapse this file" + (header.reason.map { " (" + $0.label + ")" } ?? "")))\" aria-label=\"Collapse this file\" aria-expanded=\"true\">▾</a>" }
        html += "<span class=\"path\">" + esc(file.displayPath) + "</span> <span class=\"muted\">"
        var notes = [file.untracked ? "untracked" : file.status.rawValue] + (file.symlink ? ["symlink"] : [])
        if file.modeChanged, let old = file.oldMode, let new = file.newMode { notes.append("mode \(old) → \(new)") }
        if !file.binary { notes.append("+\(file.addedCount) −\(file.removedCount)") }
        html += esc(notes.joined(separator: " · ")) + "</span><span class=\"links\">"
        html += editFile(p, file: file, committed: committed)
        let hasContent = rows.contains { $0.kind == .context }
        if hasContent {
            html += expansion.wholeFiles.contains(key) ? "<a href=\"\(link("whole", ["f": key, "on": "0"]))\">Changed lines only</a>" : "<a href=\"\(link("whole", ["f": key]))\">Whole file</a>"
        }
        if file.status != .deleted {
            let line = rows.first { $0.kind == .added }?.newLine ?? rows.first?.newLine ?? 1
            html += editorLinks(p, path: file.path, line: line)
        }
        html += "</span></div>"
        // Changed lines are always shown; say when their unchanged neighbours aren't.
        let contents = committed ? p.source.contents[file.path] : p.source.uncommittedContents[file.path]
        if !rows.isEmpty, contents == nil, !file.binary, file.status != .deleted, !file.untracked, !file.symlink {
            html += "<div class=\"filenote\">Unchanged lines aren't shown for this file (it's over 4 MB, past what one load reads, or couldn't be read).</div>"
        }
        if rows.isEmpty, let lines = file.unloadedLines {
            let size = file.byteSize.map { " (" + ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) + ")" } ?? ""
            html += "<div class=\"filenote\">Not loaded: \(lines) line\(lines == 1 ? "" : "s")\(esc(size)). <a href=\"\(link("load", ["path": file.path]))\">Show it</a></div>"
            return html + "</section>"
        }
        if rows.isEmpty {
            let what = file.notice ?? (file.binary ? "Binary file; its content isn't shown." : file.wholeReason == "mode change" ? "Only the file mode changed." : file.status == .renamed ? "Renamed without content changes." : "No lines changed.")
            if let tagged = file.units.first.flatMap({ unit in tag(ReviewRow(kind: .added, oldLine: nil, newLine: nil, text: "", unit: unit, unitLine: nil)) }) {
                html += "<div class=\"filenote\">\(esc(what)) " + (tagged.link.map { "<a href=\"\($0)\">\(esc(tagged.text))</a>" } ?? esc(tagged.text)) + "</div>"
            } else { html += "<div class=\"filenote\">\(esc(what))</div>" }
            return html + "</section>"
        }
        let highlights = committed ? p.source.highlights : p.source.uncommittedHighlights
        // Rows under a comment stay visible, so each thread has its place.
        var forced = Set<Int>()
        var threadsAfter: [Int: [ReviewPresentation.PlacedComment]] = [:]
        for placed in comments {
            guard let range = placed.range, let anchor = placed.comment.anchor else { continue }
            let matching = rows.indices.filter { i in
                anchor.side == "old" ? rows[i].kind == .removed && rows[i].oldLine.map(range.contains) == true : rows[i].kind != .removed && rows[i].newLine.map(range.contains) == true
            }
            guard let last = matching.last else { continue }
            forced.formUnion(matching)
            threadsAfter[last, default: []].append(placed)
        }
        // Comment boxes being written sit under their last line, like threads.
        var draftsAfter: [Int: [ReviewDraft]] = [:]
        for draft in committed ? drafts.lines(file.path) : [] {
            guard case .lines(_, let side, let start, let end) = draft.target else { continue }
            let matching = rows.indices.filter { i in
                side == "old" ? rows[i].kind == .removed && rows[i].oldLine.map((start...end).contains) == true : rows[i].kind != .removed && rows[i].newLine.map((start...end).contains) == true
            }
            guard let last = matching.last else { continue }
            forced.formUnion(matching)
            draftsAfter[last, default: []].append(draft)
        }
        let target = expansion.targets[(committed ? "c:" : "u:") + file.path]
        if let target { forced.formUnion(rows.indices.filter { rows[$0].kind != .removed && rows[$0].newLine.map(target.contains) == true }) }
        // Rows of units the guide collapses (round 4) stay out, and aren't built,
        // until the reviewer opens them; a comment's own lines still show.
        let folds = rows.map { row in row.unit.flatMap(fold) }
        var hidden = folds.map { $0.map { !$0.open } ?? false }
        for i in forced { hidden[i] = false }
        let inFocus = rows.indices.map { !hidden[$0] && focus(rows[$0]) }
        var visible = rows.indices.map { expansion.wholeFiles.contains(key) && !hidden[$0] }
        for i in rows.indices where inFocus[i] || forced.contains(i) {
            for j in max(0, i - contextLines)...min(rows.count - 1, i + contextLines) where !hidden[j] { visible[j] = true }
        }
        let editor = drafts.inlineEdit.flatMap { $0.section == key && $0.path == file.path ? $0 : nil }
        let editorRange = editor.map { max(1, $0.sourceLines.lowerBound - contextLines)...($0.sourceLines.upperBound + contextLines) }
        func replaces(_ row: ReviewRow) -> Bool {
            guard let editor, let editorRange else { return false }
            if let line = row.newLine { return editorRange.contains(line) }
            guard let index = row.hunk, file.hunks.indices.contains(index) else { return false }
            let hunk = file.hunks[index]
            return hunk.newCount > 0 && editor.sourceLines.contains(hunk.newStart)
                && editor.sourceLines.contains(hunk.newStart + hunk.newCount - 1)
        }
        if editor != nil {
            for i in rows.indices where !hidden[i] && replaces(rows[i]) { visible[i] = true }
        }
        /// The end of the run of hidden rows starting at `i`: folded and other rows apart.
        func runEnd(_ i: Int) -> Int { var j = i; while j < rows.count, !visible[j], hidden[j] == hidden[i] { j += 1 }; return j }
        // Gaps the reviewer opened, each with a link to fold it again.
        var opened: [Int: Int] = [:]
        var i = 0
        while i < rows.count {
            guard !visible[i] else { i += 1; continue }
            let j = runEnd(i)
            if !hidden[i], expansion.gaps.contains("\(key):\(i)") { for k in i..<j { visible[k] = true }; opened[i] = j - i }
            i = j
        }
        let shown = visible.filter { $0 }.count
        // Explicitly opened gaps must not use up the preview allowance and hide
        // rows the reviewer could already see (including the scroll anchor).
        let previewed = shown - opened.values.reduce(0, +)
        let folded = previewed > foldThreshold && !expansion.unfolded.contains(view + ":" + key) && target == nil
        // Side by side (#308): old line number, sign, code and label on each side.
        let split = Self.split, cols = split ? 8 : 5
        html += split ? "<table class=\"diff split\">" : "<table class=\"diff\">"
        var emittedEditor = false
        let canEdit = p.fileEditUnavailable(file) == nil
        var emitted = 0, previewLimit = foldedRows
        // j/k move between blocks of the rows in focus: each block's rows share a
        // data-nav ID, and its first row says which head line `o` opens.
        var block: String?
        func openLine(_ i: Int) -> Int {
            if let line = rows[i].newLine { return line }
            if let hunk = rows[i].hunk, file.hunks.indices.contains(hunk) { return max(1, file.hunks[hunk].insertionPoint) }
            return 1
        }
        i = 0
        while i < rows.count {
            if !visible[i], hidden[i] {
                let j = runEnd(i), run = rows[i..<j]
                let units = Array(Set(run.compactMap(\.unit))).sorted()
                let expand = link("expand", ["k": units.map { "unit:\($0)" }.joined(separator: ",")])
                var reasons: [String] = []
                for unit in units { if let reason = fold(unit)?.reason, !reason.isEmpty, !reasons.contains(reason) { reasons.append(reason) } }
                let label = ReviewCollapsing.Reason(text: reasons.joined(separator: "; "), byAgent: true).label
                let added = run.filter { $0.kind == .added }.count, removed = run.filter { $0.kind == .removed }.count
                html += "<tr class=\"gap folded\" data-nav=\"fold-\(key)-\(i)\" data-expand=\"\(expand)\"><td colspan=\"\(cols)\"><a href=\"\(expand)\">▸ Show \(j - i) collapsed line\(j - i == 1 ? "" : "s")</a> <span class=\"muted\">+\(added) −\(removed) · \(esc(label))</span></td></tr>"
                block = nil
                i = j; continue
            }
            if !visible[i] {
                let j = runEnd(i)
                let changed = rows[i..<j].filter { $0.kind != .context }.count
                html += "<tr class=\"gap\"><td colspan=\"\(cols)\"><a href=\"\(link("gap", ["k": "\(key):\(i)"]))\">⋯ Show \(j - i) line\(j - i == 1 ? "" : "s")" + (changed > 0 ? " (\(changed) changed)" : "") + "</a></td></tr>"
                block = nil
                i = j; continue
            }
            previewLimit += opened[i] ?? 0
            if folded, emitted >= previewLimit {
                html += "<tr class=\"gap\"><td colspan=\"\(cols)\"><a href=\"\(link("unfold", ["k": view + ":" + key]))\">⋯ Show the remaining \(shown - emitted) lines of this file</a></td></tr>"
                break
            }
            // A collapsed unit the reviewer opened: a link to collapse it again where it starts.
            if let unit = rows[i].unit, let f = folds[i], f.open, i == 0 || rows[i - 1].unit != unit {
                let again = link("expand", ["k": "unit:\(unit)", "on": "0"])
                html += "<tr class=\"gap open\" data-collapse=\"\(again)\"><td colspan=\"\(cols)\"><a href=\"\(again)\">Collapse these lines</a> <span class=\"muted\">\(esc(ReviewCollapsing.Reason(text: f.reason, byAgent: true).label))</span></td></tr>"
                block = nil
            }
            if let count = opened[i] {
                html += "<tr class=\"gap open\"><td colspan=\"\(cols)\"><a href=\"\(link("gap", ["k": "\(key):\(i)", "on": "0"]))\">Hide these \(count) line\(count == 1 ? "" : "s")</a></td></tr>"
                block = nil
            }
            // Side by side, the changed rows shown together up to the next fold, gap or
            // unit link pair up (`ReviewSplit`); unified, one row at a time.
            var j = i + 1
            if split, rows[i].kind != .context {
                while j < rows.count, visible[j], rows[j].kind != .context, rows[j].hunk == rows[i].hunk, opened[j] == nil,
                      !(rows[j].unit != nil && folds[j]?.open == true && rows[j - 1].unit != rows[j].unit) { j += 1 }
            }
            let lines = split ? ReviewSplit.lines(rows[i..<j]) : [ReviewSplit.Line(old: i, new: i)]
            for line in lines {
                let sides = (line.old == line.new ? [line.old] : [line.old, line.new]).compactMap { $0 }, first = sides.min()!
                var nav: (id: String, line: Int?)?
                if sides.contains(where: { inFocus[$0] && rows[$0].kind != .context }) {
                    if block == nil || (first > 0 && rows[first - 1].hunk != rows[first].hunk) {
                        let id = "\(key)-\(first)"
                        block = id
                        nav = (id, openLine(first))
                    } else { nav = (block!, nil) }
                } else { block = nil }
                let covered = sides.filter { replaces(rows[$0]) }
                if let editor, !covered.isEmpty, !emittedEditor {
                    html += inlineEditor(editor, columns: cols)
                    emittedEditor = true
                }
                let shown = ReviewSplit.Line(old: line.old.flatMap { covered.contains($0) ? nil : $0 },
                                             new: line.new.flatMap { covered.contains($0) ? nil : $0 })
                let edit: String
                if p.source.remoteHost != nil, let at = nav?.line {
                    edit = editFile(p, file: file, line: at, committed: committed)
                } else if canEdit, let new = shown.new.flatMap({ rows[$0].newLine }) {
                    let help = "Edit line \(new) in the diff"
                    let href = link("edithunk", ["path": file.path, "k": key, "line": String(new), "working": committed ? "0" : "1"])
                    edit = "<a class=\"edithere\" href=\"\(href)\" aria-label=\"\(help)\" title=\"\(help)\">✎</a>"
                } else if let at = nav?.line, let hunk = rows[first].hunk, file.hunks[hunk].newCount == 0 {
                    edit = editFile(p, file: file, line: at, committed: committed)
                } else { edit = "" }
                if split, shown.old != nil || shown.new != nil {
                    html += splitRow(rows, shown, path: file.path, committed: committed, focus: { inFocus[$0] }, tag: tag, html: { highlights.html($0, path: file.path) }, nav: nav, edit: edit)
                } else if !split, covered.isEmpty {
                    html += row(rows[i], path: file.path, committed: committed, focus: inFocus[i], tag: tag(rows[i]), html: highlights.html(rows[i], path: file.path), nav: nav, edit: edit)
                }
                // Comment boxes go above threads on their last row, keeping the old side first.
                for k in sides {
                    for draft in draftsAfter[k] ?? [] { html += "<tr class=\"threadrow\"><td colspan=\"\(cols)\">" + composer(draft, drafts) + "</td></tr>"; block = nil }
                    for placed in threadsAfter[k] ?? [] { html += "<tr class=\"threadrow\"><td colspan=\"\(cols)\">" + thread(placed, p, location: false, drafts, expansion: expansion) + "</td></tr>"; block = nil }
                }
            }
            emitted += j - i; i = j
        }
        return html + "</table></section>"
    }

    private static func inlineEditor(_ edit: InlineEdit, columns: Int) -> String {
        let values = ["d": edit.id]
        let size = min(16, max(3, edit.diskLines.count))
        let lines = edit.diskLines.lowerBound == edit.diskLines.upperBound ? "Line \(edit.diskLines.lowerBound)"
            : "Lines \(edit.diskLines.lowerBound)–\(edit.diskLines.upperBound)"
        var html = "<tr class=\"inline-edit\"><td colspan=\"\(columns)\"><div id=\"composer-\(esc(edit.id))\">"
        html += "<div class=\"inline-edit-title\"><label for=\"draft-\(esc(edit.id))\">\(lines) · Working file</label>"
        html += "<a href=\"\(link("wholehunk", values))\">Open Whole File</a></div>"
        html += "<textarea id=\"draft-\(esc(edit.id))\" data-caret=\"\(edit.caret)\" rows=\"\(size)\" wrap=\"off\" spellcheck=\"false\""
        html += (edit.busy ? " readonly" : "") + ">\n" + esc(edit.text) + "</textarea>"
        if let problem = edit.problem { html += "<div class=\"inline-edit-problem\" role=\"alert\">" + esc(problem) + "</div>" }
        html += "<div class=\"inline-edit-actions\"><a href=\"\(link("cancelhunk", values))\">Cancel</a>"
        if edit.conflict {
            html += "<a class=\"button\" href=\"\(link("reloadhunk", values))\">Reload Diff</a>"
        } else if edit.busy {
            html += "<span class=\"muted\" role=\"status\">Saving…</span>"
        } else {
            html += "<a class=\"button\" href=\"\(link("savehunk", values))\" title=\"Save (⌘S)\">Save</a>"
        }
        return html + "</div></div></td></tr>"
    }

    /// A file shown collapsed (round 4): its name, counts and why, and a link (or
    /// `e` on it) to show it. Its rows aren't built until then.
    static func collapsedFile(_ p: ReviewPresentation, file: ReviewDiffFile, key: String, fold: FileFold, committed: Bool = true) -> String {
        let href = fold.toggle, counts = file.binary ? file.status.rawValue : "\(file.status.rawValue) · +\(file.addedCount) −\(file.removedCount)"
        var html = "<section class=\"file folded\" id=\"file-\(key)\" data-expand=\"\(href)\"><div class=\"fh\">"
        html += "<a class=\"tog\" href=\"\(href)\" title=\"Show this file\" aria-label=\"Show this file\" aria-expanded=\"false\">▸</a>"
        html += "<span class=\"path\">" + esc(file.displayPath) + "</span> <span class=\"muted\">" + esc(counts) + "</span>"
        let at = file.hunks.first.map { max(1, $0.newStart) } ?? 1
        html += "<span class=\"links\">" + editFile(p, file: file, committed: committed)
        if p.source.remoteHost != nil, file.status != .deleted { html += editorLinks(p, path: file.path, line: at) }
        html += "</span></div>"
        html += "<div class=\"foldnote\" data-nav=\"fold-\(key)\" data-p=\"\(esc(file.path))\" data-at=\"\(at)\"><a href=\"\(href)\">▸ Show the changes</a> <span class=\"muted\">\(esc(fold.reason?.label ?? "collapsed by you"))</span></div>"
        return html + "</section>"
    }
    /// A file's collapsed state and the one header link that flips it (#219, #221). ymux
    /// or the lead collapses some files (`auto`; "file:<path>" in `expanded` opens one);
    /// the reviewer can collapse any other ("closed:file:<path>" in `expanded`). The
    /// link sits at the start of the header, where it is whether the file is open or not.
    struct FileFold {
        let collapsed: Bool
        let toggle: String
        let reason: ReviewCollapsing.Reason?
    }
    static func fileFold(_ key: String, auto: ReviewCollapsing.Reason?, _ expansion: ReviewExpansion) -> FileFold {
        if let auto {
            let open = expansion.expanded.contains(key)
            return FileFold(collapsed: !open, toggle: link("expand", ["k": key, "on": open ? "0" : "1"]), reason: auto)
        }
        let closed = "closed:" + key, isClosed = expansion.expanded.contains(closed)
        return FileFold(collapsed: isClosed, toggle: link("expand", ["k": closed, "on": isClosed ? "0" : "1"]), reason: nil)
    }
    /// The units the guide collapses, open or not, for `section`.
    static func fold(_ p: ReviewPresentation, _ expansion: ReviewExpansion) -> (Int) -> (reason: String, open: Bool)? {
        { unit in p.collapsedUnits[unit].map { ($0, expansion.expanded.contains("unit:\(unit)")) } }
    }

    /// One diff row; `html` is its highlighted code, else the text is escaped plain.
    /// `excerpt` is the step's context excerpt the row is in (#205): its line links say so.
    static func row(_ row: ReviewRow, path: String, committed: Bool, focus: Bool, tag: (text: String, link: String?, dim: Bool)?, html: String? = nil, nav: (id: String, line: Int?)? = nil,
                    excerpt: Int? = nil, edit: String = "", id: String? = nil) -> String {
        let kind = row.kind == .added ? "add" : row.kind == .removed ? "del" : "ctx"
        let dim = tag?.dim == true && !focus ? " dim" : ""
        let old = row.oldLine.map(String.init) ?? "", new = row.kind == .removed ? "" : row.newLine.map(String.init) ?? ""
        func number(_ text: String) -> String {
            guard committed, !text.isEmpty else { return esc(text) }
            return "<a href=\"\(link("line", ["path": path, "o": row.kind == .removed ? old : "", "n": new].merging(excerpt.map { ["x": String($0)] } ?? [:]) { a, _ in a }))\" title=\"Comment on this line (to comment on several, select them and press C)\">\(text)</a>"
        }
        let sign = row.kind == .added ? "+" : row.kind == .removed ? "−" : " "
        let label = tag.map { t in t.link.map { "<a href=\"\($0)\">\(esc(t.text))</a>" } ?? esc(t.text) } ?? ""
        let navigation = nav.map { " data-nav=\"\(esc($0.id))\"" + ($0.line.map { " data-at=\"\($0)\"" } ?? "") } ?? ""
        let identifier = id.map { " id=\"\(esc($0))\"" } ?? ""
        return "<tr\(identifier) class=\"r \(kind)\(dim)\" data-p=\"\(esc(path))\" data-k=\"\(committed ? "c" : "u")\" data-o=\"\(row.kind == .removed ? old : "")\" data-n=\"\(new)\"\(navigation)" + (excerpt.map { " data-x=\"\($0)\"" } ?? "") + ">"
            + "<td class=\"ln\">\(number(old))</td><td class=\"ln\">\(number(new))</td><td class=\"sg\">\(sign)</td><td class=\"cd\"\(wrapIndent(row.text))>\(html ?? code(row.text))</td><td class=\"tg\">\(edit)\(label)</td></tr>"
    }

    /// One line of a side-by-side diff (#308): the old row on the left, the new on the
    /// right, an unchanged row on both, and a blank where a side has none. As in a
    /// unified row, a line number opens a comment on its side: a removed line's on the
    /// old side, any other on the new. The row's `data-o` is its removed line and `data-n`
    /// its new line, which C and links to code read.
    static func splitRow(_ rows: [ReviewRow], _ line: ReviewSplit.Line, path: String, committed: Bool, focus: (Int) -> Bool,
                         tag: (ReviewRow) -> (text: String, link: String?, dim: Bool)?, html: (ReviewRow) -> String?, nav: (id: String, line: Int?)?, edit: String = "") -> String {
        let old = line.old.map { rows[$0] }, new = line.new.map { rows[$0] }
        func half(_ index: Int?, side: String) -> String {
            let editHere = side == "sr" ? edit : ""
            guard let index else { return "<td class=\"ln \(side) nil\"></td><td class=\"sg \(side) nil\"></td><td class=\"cd \(side) nil\"></td><td class=\"tg \(side)\">\(editHere)</td>" }
            let row = rows[index], left = side == "sl"
            let kind = row.kind == .added ? "add" : row.kind == .removed ? "del" : "ctx"
            let label = tag(row), dim = label?.dim == true && !focus(index) ? " dim" : ""
            let shown = (left ? row.oldLine : row.newLine).map(String.init) ?? ""
            var number = esc(shown)
            if committed, !shown.isEmpty {
                let target = row.kind == .removed ? ["o": shown, "n": ""] : ["o": "", "n": row.newLine.map(String.init) ?? ""]
                number = "<a href=\"\(link("line", target.merging(["path": path]) { a, _ in a }))\" title=\"Comment on this line (to comment on several, select them and press C)\">\(shown)</a>"
            }
            let sign = row.kind == .added ? "+" : row.kind == .removed ? "−" : " "
            let text = label.map { t in t.link.map { "<a href=\"\($0)\">\(esc(t.text))</a>" } ?? esc(t.text) } ?? ""
            return "<td class=\"ln \(side)\">\(number)</td><td class=\"sg \(side) \(kind)\(dim)\">\(sign)</td><td class=\"cd \(side) \(kind)\(dim)\"\(wrapIndent(row.text))>\(html(row) ?? code(row.text))</td><td class=\"tg \(side)\(dim)\">\(editHere)\(text)</td>"
        }
        let o = old?.kind == .removed ? old?.oldLine.map(String.init) ?? "" : ""
        let n = new.flatMap { $0.kind == .removed ? nil : $0.newLine }.map(String.init) ?? ""
        let navigation = nav.map { " data-nav=\"\(esc($0.id))\"" + ($0.line.map { " data-at=\"\($0)\"" } ?? "") } ?? ""
        return "<tr class=\"r s\" data-p=\"\(esc(path))\" data-k=\"\(committed ? "c" : "u")\" data-o=\"\(o)\" data-n=\"\(n)\"\(navigation)>" + half(line.old, side: "sl") + half(line.new, side: "sr") + "</tr>"
    }

    /// Where a code line continues when it wraps: past its own indentation, on a tab stop.
    /// The CSS starts the line that far to the left of the column, and WebKit measures tabs
    /// from the column's edge, so anything between tab stops would shift a tab-indented line.
    static func wrapIndent(_ text: String) -> String {
        var width = 0
        var blank = true
        for byte in text.utf8 {
            if byte == UInt8(ascii: " ") { width += 1 } else if byte == UInt8(ascii: "\t") { width = (width / tabSize + 1) * tabSize } else if byte != UInt8(ascii: "\r") { blank = false; break }
        }
        return blank ? "" : " style=\"--i:\((width + 2 + tabSize - 1) / tabSize * tabSize)ch\""
    }
    private static let tabSize = 4

    /// The file header opens at the top. A deletion-only block opens the
    /// whole-file editor near the deletion's insertion point.
    static func editFile(_ p: ReviewPresentation, file: ReviewDiffFile, line: Int? = nil, committed: Bool = true) -> String {
        let style = line == nil ? "editfile" : "edithere"
        let label = line == nil ? "Edit" : "Open whole file"
        let text = line == nil ? label : "✎"
        if let reason = p.fileEditUnavailable(file) {
            let disabled = "<span class=\"\(style) disabled\" role=\"button\" tabindex=\"0\" aria-disabled=\"true\" aria-label=\"\(esc(label + ": " + reason))\" title=\"\(esc(reason))\">\(text)</span>"
            if p.source.remoteHost != nil, let line, file.status != .deleted {
                return disabled + remoteEditorLink(path: file.path, line: line)
            }
            return disabled
        }
        var values = ["path": file.path]
        if let line { values["line"] = String(line) }
        if !committed { values["working"] = "1" }
        let help = line.map { "Open the whole file at line \($0). This block only removes lines." } ?? "Edit the working file"
        return "<a class=\"\(style)\" href=\"\(link("editfile", values))\" aria-label=\"\(help)\" title=\"\(help)\">\(text)</a>"
    }

    private static func remoteEditorLink(path: String, line: Int) -> String {
        "<a class=\"remote-vscode\" href=\"\(link("open", ["path": path, "line": String(line), "editor": "remote-code"]))\" title=\"Open this file at line \(line) in VS Code\">Open in VS Code</a>"
    }

    /// Editor links, and the copyable host path for a remote checkout.
    static func editorLinks(_ p: ReviewPresentation, path: String, line: Int) -> String {
        if let host = p.source.remoteHost {
            return remoteEditorLink(path: path, line: line)
                + "<a href=\"\(link("open", ["path": path, "line": String(line), "editor": "copy"]))\" title=\"\(esc("Copy the file's path on " + host))\">Copy path</a>"
        }
        return "<a href=\"\(link("open", ["path": path, "line": String(line), "editor": "idea"]))\">IDEA</a><a href=\"\(link("open", ["path": path, "line": String(line), "editor": "code"]))\">VS Code</a>"
    }

    /// A step's context excerpt number `excerpt`, with the comment threads and boxes on its lines (#205).
    static func contextSection(_ context: ReviewContext, _ p: ReviewPresentation, highlighted: [String]? = nil, excerpt: Int? = nil, step: String? = nil,
                               comments: [ReviewPresentation.PlacedComment] = [], drafts: Drafts = Drafts(), expansion: ReviewExpansion = ReviewExpansion()) -> String {
        var html = "<section class=\"file context\"" + (excerpt.map { " id=\"context-\($0)\"" } ?? "") + "><div class=\"fh\"><span class=\"path\">Context · " + esc(context.file) + "</span> <span class=\"muted\">unchanged code</span><span class=\"links\">"
        let start = p.contextRange(context)?.lowerBound ?? 0
        if start > 0 {
            html += editorLinks(p, path: context.file, line: start)
        }
        html += "</span></div>"
        if !p.hasDiff { html += "<div class=\"filenote\">As quoted in the guide.</div>" }
        else if start == 0 { html += "<div class=\"filenote\">This code changed after the guide was written; here it is as the guide quoted it.</div>" }
        html += "<table class=\"diff\">"
        let boxes = excerpt.flatMap { k in step.map { drafts.context(k, step: $0) } } ?? []
        for (k, text) in context.lines.enumerated() {
            let line = start > 0 ? start + k : nil
            let code = highlighted.flatMap { $0.indices.contains(k) ? $0[k] : nil }
            html += row(ReviewRow(kind: .context, oldLine: nil, newLine: line, text: text, unit: nil, unitLine: nil), path: context.file, committed: line != nil, focus: true,
                        tag: nil, html: code, excerpt: excerpt, id: excerpt.map { "context-\($0)-line-\(k)" })
            // Threads and comment boxes sit under their last line, as in a diff.
            guard let line else { continue }
            for draft in boxes { if case .lines(_, _, _, let end) = draft.target, end == line { html += "<tr class=\"threadrow\"><td colspan=\"5\">" + composer(draft, drafts) + "</td></tr>" } }
            for placed in comments where placed.range?.upperBound == line { html += "<tr class=\"threadrow\"><td colspan=\"5\">" + thread(placed, p, location: false, drafts, expansion: expansion) + "</td></tr>" }
        }
        return html + "</table></section>"
    }

    static func thread(_ placed: ReviewPresentation.PlacedComment, _ p: ReviewPresentation, location: Bool, _ drafts: Drafts = Drafts(), navigable: Bool = false, expansion: ReviewExpansion = ReviewExpansion()) -> String {
        let comment = placed.comment
        var nav = ""
        if navigable {
            nav = " data-nav=\"t-\(esc(comment.id))\""
            if let path = placed.path, let range = placed.range, comment.anchor?.side == "new" { nav += " data-p=\"\(esc(path))\" data-at=\"\(range.lowerBound)\"" }
        }
        // A resolved or dismissed thread folds to one line, as on GitHub (#201), unless the
        // reviewer opened it or is writing a reply in it.
        let editing = drafts.edit(comment.id)
        let folded = comment.status == .resolved && !expansion.expanded.contains(threadKey(comment.id)) && drafts.reply(comment.id) == nil && editing == nil
        var html = "<div class=\"thread \(comment.status.rawValue)\(placed.outdated ? " outdated" : "")\(folded ? " folded" : "")\" id=\"comment-\(esc(comment.id))\"\(nav)>"
        if location {
            var parts: [String] = []
            if let stepID = comment.stepID, let number = p.version.stepNumber(stepID) { parts.append("Step \(number)") }
            else if comment.stepID != nil { parts.append("a step not in version \(p.version.number)") }
            else if comment.isOnSummary { parts.append("Summary") }
            if let anchor = comment.anchor {
                let lines = placed.range.map { $0.lowerBound == $0.upperBound ? "line \($0.lowerBound)" : "lines \($0.lowerBound)–\($0.upperBound)" }
                // On a content step's text (#417): its Markdown source lines.
                if anchor.isText { parts.append(placed.outdated ? esc(anchor.lineLabel.prefix(1).uppercased() + anchor.lineLabel.dropFirst()) + " (outdated)" : "Text " + (lines ?? "")) }
                else {
                    let label = placed.outdated ? anchor.lineLabel + " (outdated)" : (anchor.side == "old" ? "removed " : "") + (lines ?? anchor.lineLabel)
                    parts.append(esc(placed.path ?? anchor.file) + " " + esc(label))
                }
            }
            var place = parts.joined(separator: " · ")
            // The place opens the thread where it sits in the code (#247), unless only this list shows it.
            if navigable, !place.isEmpty, p.view(showing: placed) != nil { place = "<a href=\"\(link("thread", ["c": comment.id]))\" title=\"Show this thread in its place\">" + place + "</a>" }
            html += "<div class=\"where\">" + place + (comment.version != p.version.number ? (place.isEmpty ? "" : " · ") + "written on version \(comment.version)" : "") + "</div>"
            // The lines it's on, so it can be read and answered here (#247).
            if !folded, let anchor = comment.anchor {
                html += "<pre class=\"quoted\">" + anchor.lines.map(esc).joined(separator: "\n") + "</pre>"
            }
        }
        if folded { return html + foldedSummary(comment, p) + "</div>" }
        // The thread's status sits on its first message; a question for the
        // reviewer is marked on the message that asks it (the latest one).
        let asking = comment.status == .asked ? comment.replies.lastIndex { $0.authorID != "human" && $0.asksUser == true } ?? comment.replies.lastIndex { $0.authorID != "human" } : nil
        var status = comment.status == .asked && asking != nil ? nil : statusLabel(comment.status, heading: false)
        // An agent's own comment (#195) shows its kind, and what the reviewer made of it.
        if comment.dismissedAt != nil { status = "Dismissed" }
        var marks = ""
        if comment.isAgent {
            if let kind = comment.kindLabel, let raw = comment.kind { marks += "<span class=\"pill kind \(esc(raw))\">\(esc(kind))</span>" }
            if comment.adoptedAt != nil { marks += "<span class=\"pill adopted\">Adopted</span>" }
            if comment.status == .agent { status = nil }
        }
        if comment.postedAt != nil { marks += postedMark(comment); status = nil }
        // The lead was asked to proofread it and hasn't answered yet (#452).
        if comment.proofreadPending() { marks += "<span class=\"pill proofreading\" title=\"The lead was asked to check this comment; its suggestions come in this thread\">Lead is checking…</span>" }
        // The reviewer's own comment to post is edited in place (#285).
        if let editing, !comment.isAgent { html += "<div class=\"tr\">" + composer(editing, drafts, original: comment.textToPost) + "</div>" }
        else {
            if !comment.isAgent, let edited = comment.editedAt { marks += editedMark(edited) }
            html += message(author: p.author(comment.authorID, stored: comment.authorName), human: comment.authorID == "human", date: comment.createdAt, body: comment.body, commit: nil, pill: status, pillClass: comment.status.rawValue, marks: marks)
        }
        // An adopted agent comment the reviewer reworded (#285): the agent's message stays as
        // it wrote it, and the reviewer's wording to post follows it.
        if comment.isAgent, comment.adoptedAt != nil || comment.postedAt != nil {
            if let editing { html += "<div class=\"tr\">" + composer(editing, drafts, original: comment.textToPost) + "</div>" }
            else if let wording = comment.postText {
                html += message(author: "You", human: true, date: comment.editedAt ?? comment.createdAt, body: wording, commit: nil, pill: comment.postedAt != nil ? "Posted wording" : "Your wording to post", pillClass: "held")
            }
        }
        for (k, reply) in comment.replies.enumerated() {
            let asks = k == asking
            let changes = reply.commit.map { commitPreview($0, p.source.commits[$0], open: expansion.expanded.contains("commit:" + $0)) } ?? ""
            html += message(author: p.author(reply.authorID, stored: reply.authorName), human: reply.authorID == "human", date: reply.createdAt, body: reply.body, commit: reply.commit,
                            pill: asks ? statusLabel(.asked, heading: false) : nil, pillClass: asks ? "asked" : "", extra: changes)
        }
        let reply = drafts.reply(comment.id)
        if let reply { html += "<div class=\"tr\">" + composer(reply, drafts) + "</div>" }
        // A comment kept to post later (#212) isn't the lead's: it can be edited (#285), sent to
        // it, or deleted (#286). Once posted it is the agent's record of what went out: it only folds again.
        if comment.held == true {
            html += "<div class=\"tc\">"
            if comment.postedAt != nil {
                html += "<a href=\"\(link("expand", ["k": threadKey(comment.id), "on": "0"]))\">Collapse</a>"
            } else if comment.status == .held {
                // While it's being edited, the box's Save and Cancel are its controls.
                if editing == nil {
                    html += "<a href=\"\(link("edit", ["c": comment.id]))\" title=\"Change the comment before it's posted\">Edit</a>"
                    // Once the lead has answered here, such as with suggestions, the reviewer can answer back (#452).
                    if comment.canReplyWhileKept, reply == nil { html += "<a href=\"\(link("reply", ["c": comment.id]))\" title=\"Answer the lead; the comment stays kept to post\">Reply</a>" }
                    html += proofreadLink(comment)
                    html += "<a href=\"\(link("sendkept", ["c": comment.id]))\" title=\"Send it to the goal's lead, which answers in the thread\">Send to agent</a>"
                    html += deleteLink(comment)
                }
            } else {
                // Not posted: an older "Don't post", before Delete replaced it.
                html += "<a href=\"\(link("resolve", ["c": comment.id, "on": "0"]))\">Keep to post</a>" + deleteLink(comment) + "<a href=\"\(link("expand", ["k": threadKey(comment.id), "on": "0"]))\">Collapse</a>"
            }
            return html + "</div></div>"
        }
        html += "<div class=\"tc\">" + (reply == nil ? "<a href=\"\(link("reply", ["c": comment.id]))\">Reply</a>" : "")
        if comment.isAgent, comment.dismissedAt == nil {
            // Adopt: the reviewer agrees and takes the comment as their own; Dismiss: they don't, and it closes.
            html += comment.adoptedAt == nil ? "<a href=\"\(link("adopt", ["c": comment.id, "on": "1"]))\" title=\"Take this comment as your own\">Adopt</a>"
                : "<a href=\"\(link("adopt", ["c": comment.id, "on": "0"]))\" title=\"Take it off the comments to post; the agent's comment stays\">Un-adopt</a>"
            // The wording to post, not the agent's message (#285).
            if comment.canEditForPosting, editing == nil {
                html += "<a href=\"\(link("edit", ["c": comment.id]))\" title=\"Change the wording that will be posted; the agent's comment stays as it wrote it\">Edit for posting</a>"
                html += proofreadLink(comment)
            }
            if comment.status != .resolved { html += "<a href=\"\(link("dismiss", ["c": comment.id, "on": "1"]))\" title=\"You don't agree; closes the thread\">Dismiss</a>" }
        }
        html += comment.status == .resolved ? "<a href=\"\(link("resolve", ["c": comment.id, "on": "0"]))\">Reopen</a>" : "<a href=\"\(link("resolve", ["c": comment.id, "on": "1"]))\">Resolve</a>"
        if comment.status == .resolved { html += "<a href=\"\(link("expand", ["k": threadKey(comment.id), "on": "0"]))\">Collapse</a>" }
        return html + "</div></div>"
    }
    /// Asks the lead to proofread one comment waiting to be posted (#452); while it hasn't
    /// answered, the link says so instead.
    static func proofreadLink(_ comment: ReviewComment) -> String {
        guard comment.awaitsPosting else { return "" }
        if comment.proofreadPending() { return "<span class=\"muted\" title=\"The lead's suggestions come in this thread\">Proofreading…</span>" }
        return "<a href=\"\(link("proofread", ["c": comment.id]))\" title=\"Ask the lead to check this comment and suggest corrections in this thread; the comment stays yours to edit\">Proofread</a>"
    }
    /// Deletes the reviewer's own comment kept to post (#286); the app asks first.
    static func deleteLink(_ comment: ReviewComment) -> String {
        "<a href=\"\(link("delete", ["c": comment.id]))\" title=\"Delete this comment; it never went to the lead\">Delete</a>"
    }
    static func editedMark(_ date: Date) -> String {
        "<span class=\"when\" title=\"Edited \(esc(date.formatted(date: .abbreviated, time: .shortened)))\">· edited</span>"
    }
    /// "Posted", linked to where an agent said it posted the comment (#212).
    static func postedMark(_ comment: ReviewComment) -> String {
        let title = comment.postedAt.map { " title=\"Posted \(esc($0.formatted(date: .abbreviated, time: .shortened)))\"" } ?? ""
        if let text = comment.postedURL, let url = LedgerMarkdown.linkURL(text), url.scheme?.hasPrefix("http") == true {
            return "<a class=\"pill posted\" href=\"\(esc(url.absoluteString))\"\(title)>Posted ↗</a>"
        }
        return "<span class=\"pill posted\"\(title)>Posted</span>"
    }
    /// The expansion key of a resolved thread the reviewer opened (#201).
    public static func threadKey(_ commentID: String) -> String { "thread:" + commentID }
    /// A folded thread's one line: its outcome, who started it, how it begins and how many replies follow.
    static func foldedSummary(_ comment: ReviewComment, _ p: ReviewPresentation) -> String {
        let outcome = comment.postedAt != nil ? "Posted" : comment.dismissedAt != nil ? "Dismissed" : comment.held == true ? "Not posted" : statusLabel(.resolved, heading: false)
        let author = p.author(comment.authorID, stored: comment.authorName).components(separatedBy: " · ")[0]
        let opening = comment.body.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        let excerpt = opening.count > 120 ? String(opening.prefix(119)) + "…" : opening
        let replies = comment.replies.count == 0 ? "" : " · \(comment.replies.count) \(comment.replies.count == 1 ? "reply" : "replies")"
        return "<a class=\"fold\" href=\"\(link("expand", ["k": threadKey(comment.id)]))\" title=\"Show the conversation\"><span class=\"pill resolved\">\(outcome)</span>"
            + "<span class=\"who\">\(esc(author))</span><span class=\"ex\">\(esc(excerpt))</span><span class=\"n\">\(replies)</span></a>"
    }
    public static func statusLabel(_ status: ReviewComment.Status, heading: Bool) -> String {
        switch status {
        case .open: "Waiting for the agent"
        case .asked: heading ? "Questions for you" : "Asks you"
        case .agent: heading ? "From the agent" : "Agent comment"
        case .replied: "Replied"
        case .held: heading ? "Kept to post" : "To post"
        case .resolved: "Resolved"
        }
    }
    /// One message in a thread (round 4): an initial in a column on the left, the
    /// reviewer's own messages in the accent (with the discussion's accent edge)
    /// and the agent's neutral, so the two sides read apart at a glance. `author`
    /// is "You" or "Lead · model".
    static func message(author: String, human: Bool, date: Date, body: String, commit: String?, pill: String?, pillClass: String, extra: String = "", marks: String = "") -> String {
        let parts = author.components(separatedBy: " · "), role = parts[0]
        let initial = role.first.map { String($0).uppercased() } ?? "?"
        var html = "<div class=\"msg\(human ? " human" : " agent")\(pillClass == "asked" && !human ? " asks" : "")\"><div class=\"av\" aria-hidden=\"true\">\(esc(initial))</div><div class=\"mb\">"
        html += "<div class=\"by\"><span class=\"who\">\(esc(role))</span>" + (parts.count > 1 ? "<span class=\"model\">\(esc(parts.dropFirst().joined(separator: " · ")))</span>" : "")
        html += "<span class=\"when\">\(esc(date.formatted(date: .abbreviated, time: .shortened)))</span>"
        if let commit { html += "<span class=\"commit\">commit <code>\(short(commit))</code></span>" }
        html += marks
        if let pill { html += "<span class=\"pill \(pillClass)\">\(esc(pill))</span>" }
        return html + "</div><div class=\"md\">" + LedgerMarkdown.render(body) + "</div>" + extra + "</div></div>"
    }
    public static let commitRowLimit = 400
    /// A reply's commit under it (round 4), read only once the reviewer opens it
    /// (R4-3): each file's changed lines, up to `commitRowLimit` rows.
    static func commitPreview(_ sha: String, _ loaded: Result<ReviewDiff, YmuxError>?, open: Bool) -> String {
        let name = "<code>" + esc(String(sha.prefix(7))) + "</code>"
        guard open else { return "<div class=\"commitdiff\"><a href=\"\(link("expand", ["k": "commit:" + sha]))\">▸ Show changes in \(name)</a></div>" }
        let hide = "<a href=\"\(link("expand", ["k": "commit:" + sha, "on": "0"]))\">▾ Hide changes in \(name)</a>"
        switch loaded {
        case nil: return "<div class=\"commitdiff\">\(hide) <span class=\"muted\">Reading…</span></div>"
        case .failure(let error):
            let large = error.localizedDescription.contains("more than") ? " Run <code>git show \(esc(String(sha.prefix(12))))</code> in the checkout to read it." : ""
            return "<div class=\"commitdiff\">\(hide)<div class=\"filenote\">ymux can't show it here: \(esc(error.localizedDescription)).\(large)</div></div>"
        case .success(let diff):
            var html = "<div class=\"commitdiff\">\(hide) <span class=\"muted\">+\(diff.addedCount) −\(diff.removedCount)</span><div class=\"cdiff\">"
            var budget = commitRowLimit, left = 0
            for file in diff.files {
                html += "<div class=\"cdf\"><span class=\"path\">" + esc(file.displayPath) + "</span> <span class=\"muted\">" + esc(file.binary ? file.status.rawValue : "+\(file.addedCount) −\(file.removedCount)") + "</span></div>"
                var rows = ""
                for hunk in file.hunks {
                    // Only the rows shown are built.
                    let lines = hunk.removed.map { (ReviewRow.Kind.removed, $0) } + hunk.added.map { (ReviewRow.Kind.added, $0) }
                    guard budget > 0 else { left += lines.count; continue }
                    for (k, line) in lines.prefix(budget).enumerated() {
                        let removed = line.0 == .removed, offset = removed ? k : k - hunk.removed.count
                        rows += row(ReviewRow(kind: line.0, oldLine: removed ? hunk.oldStart + offset : nil, newLine: removed ? nil : hunk.newStart + offset, text: line.1, unit: nil, unitLine: nil),
                                    path: file.path, committed: false, focus: true, tag: nil)
                    }
                    left += max(0, lines.count - budget); budget -= min(budget, lines.count)
                }
                if !rows.isEmpty { html += "<table class=\"diff\">" + rows + "</table>" }
            }
            if left > 0 { html += "<div class=\"filenote\">\(left) more changed line\(left == 1 ? "" : "s") not shown here.</div>" }
            return html + "</div></div>"
        }
    }
    static func viewedControl(id: String, viewed: Bool, next: String?) -> String {
        if viewed {
            return "<div class=\"viewed\">✓ Viewed · <a href=\"\(link("viewed", ["step": id, "on": "0"]))\">Mark not viewed</a>" + (next.map { " · <a href=\"\(link("view", ["step": $0]))\">Next step</a>" } ?? "") + "</div>"
        }
        var html = "<div class=\"viewed\"><a class=\"button\" href=\"\(link("viewed", ["step": id, "on": "1"]))\">Mark viewed</a>"
        if let next { html += "<a class=\"button\" href=\"\(link("viewed", ["step": id, "on": "1", "next": next]))\">Mark viewed and go to the next step</a>" }
        return html + "</div>"
    }
    static func unassignedDescription(_ p: ReviewPresentation) -> String {
        var parts: [String] = []
        if !p.assignment.unassigned.isEmpty { parts.append("\(p.unassignedLineCount) committed line\(p.unassignedLineCount == 1 ? "" : "s") in no step") }
        if p.uncommittedFileCount > 0 { parts.append("\(p.uncommittedFileCount) file\(p.uncommittedFileCount == 1 ? "" : "s") with uncommitted changes") }
        return parts.joined(separator: " and ") + "."
    }

    /// The diff lines around an anchor, shown in the comment's draft: up to two
    /// rows of context on each side, as `+`/`-`/space lines with line numbers.
    public static func excerpt(_ p: ReviewPresentation, path: String, side: String, range: ClosedRange<Int>) -> String {
        let committed = p.source.diff.files.first { $0.path == path }
        let rows = committed?.rows(newLines: p.source.contents[path]) ?? (p.source.contents[path] ?? []).enumerated().map { ReviewRow(kind: .context, oldLine: nil, newLine: $0.offset + 1, text: $0.element, unit: nil, unitLine: nil) }
        let hits = rows.indices.filter { i in side == "old" ? rows[i].kind == .removed && rows[i].oldLine.map(range.contains) == true : rows[i].kind != .removed && rows[i].newLine.map(range.contains) == true }
        guard let first = hits.first, let last = hits.last else { return "" }
        return rows[max(0, first - 2)...min(rows.count - 1, last + 2)].map { row in
            let sign = row.kind == .added ? "+" : row.kind == .removed ? "-" : " "
            let number = row.kind == .removed ? row.oldLine.map { "old \($0)" } ?? "" : row.newLine.map(String.init) ?? ""
            return sign + " " + String(repeating: " ", count: max(0, 7 - number.count)) + number + "  " + row.text
        }.joined(separator: "\n")
    }

    // MARK: Helpers

    static func esc(_ text: String) -> String { LedgerMarkdown.escape(text) }
    /// A code line, escaped. A CR (a CRLF file's line ending) shows as a muted ␍:
    /// HTML would otherwise turn it into a line break.
    static func code(_ text: String) -> String {
        esc(text).replacingOccurrences(of: "\r", with: "<span class=\"cr\" title=\"Carriage return\">␍</span>")
    }
    static func short(_ sha: String) -> String { esc(String(sha.prefix(10))) }
    /// Dark or white text, whichever reads on a color.
    static func ink(on hex: String) -> String {
        let value = UInt32(WorkspaceTheme.normalizedHex(hex) ?? "000000", radix: 16) ?? 0
        let lightness = (0.2126 * Double((value >> 16) & 255) + 0.7152 * Double((value >> 8) & 255) + 0.0722 * Double(value & 255)) / 255
        return lightness > 0.55 ? "1a1a1a" : "ffffff"
    }
    /// An app action link; `ReviewPage.action` reads it back.
    public static func link(_ operation: String, _ items: [String: String]) -> String {
        var parts = URLComponents(); parts.scheme = "ymux-review"; parts.host = operation
        parts.queryItems = items.isEmpty ? nil : items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return esc(parts.url?.absoluteString ?? "ymux-review://" + operation)
    }
    /// The operation and values of a `ymux-review:` link.
    public static func action(_ url: URL) -> (operation: String, values: [String: String])? {
        guard url.scheme == "ymux-review", let host = url.host, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return (host, Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first }))
    }

    /// Reads the reviewer's text selection in the page as the rows it spans:
    /// `{p: path, k: "c"|"u", x: context excerpt or "", rows: [[old, new], …]}`, or `{error}`.
    /// In a content step's text (#417), the source lines of the blocks it spans: `{t: step ID, s, e}`. Runs as an
    /// app-evaluated script (page JavaScript is off). In a side-by-side diff (#308) a selection
    /// within one side reads only that side's lines: the right side's new lines, or the
    /// left side's removed lines (and its unchanged ones, which are on the new side).
    public static let selectionScript = #"""
    (()=>{const s=window.getSelection();if(!s||s.rangeCount===0||s.isCollapsed)return null;
    const el=n=>n&&(n.nodeType===1?n:n.parentElement),row=n=>{n=el(n);return n?n.closest('tr.r'):null};
    const side=n=>{n=el(n);const c=n&&n.closest('td');return c?(c.classList.contains('sl')?'l':c.classList.contains('sr')?'r':''):''};
    let a=row(s.anchorNode),b=row(s.focusNode);
    if(!a&&!b){const blk=n=>{n=el(n);return n&&!n.closest('.thread,.composer')?n.closest('.md.text .tb'):null};let x=blk(s.anchorNode),y=blk(s.focusNode);if(!x&&!y)return null;if(!x)x=y;if(!y)y=x;
    const t=x.closest('.md.text');if(t!==y.closest('.md.text'))return {error:'Select text in one step to comment on it.'};
    return {t:t.dataset.step,s:Math.min(+x.dataset.s,+y.dataset.s),e:Math.max(+x.dataset.e,+y.dataset.e)}}
    if(!a)a=b;if(!b)b=a;
    if(a.dataset.p!==b.dataset.p||a.closest('section')!==b.closest('section'))return {error:'Select lines in one file to comment on them.'};
    const one=side(s.anchorNode)===side(s.focusNode)?side(s.anchorNode):'';
    const rows=[...a.closest('section').querySelectorAll('tr.r')];let i=rows.indexOf(a),j=rows.indexOf(b);if(i>j)[i,j]=[j,i];
    return {p:a.dataset.p,k:a.dataset.k,x:a.dataset.x||'',rows:rows.slice(i,j+1).map(r=>{let o=r.dataset.o||'',n=r.dataset.n||'';if(one==='l'&&(o||r.querySelector('td.cd.sl.nil')))n='';if(one==='r')o='';return [o,n]})}})()
    """#

    /// Token colors for highlight.js's classes (round 2). A dark theme with a terminal
    /// palette (Monokai) colors code with it, the way its editor does; other
    /// themes use GitHub's dark or light syntax colors, picked by the code
    /// background's lightness. A light palette's ANSI colors are chosen for terminal
    /// text, so they don't take part. Comments use the theme's `codeComment` color (#206).
    /// The review's token colors: the theme's own, over the defaults for its background.
    public static func syntaxColors(_ theme: WorkspaceTheme) -> [String: String] {
        var colors = defaultSyntaxColors(theme)
        for (token, value) in theme.syntax ?? [:] {
            if WorkspaceTheme.SyntaxToken(rawValue: token) != nil, let hex = WorkspaceTheme.normalizedHex(value) { colors[token] = hex }
        }
        return colors
    }
    private static func defaultSyntaxColors(_ theme: WorkspaceTheme) -> [String: String] {
        let comment = theme.color(.codeComment)
        if let p = theme.terminalPalette, p.count == 16, !theme.isLight(theme.code) {
            return ["keyword": p[1], "title": p[2], "constant": p[5], "string": p[3], "builtin": p[4], "comment": comment, "tag": p[1], "bullet": p[3]]
        }
        return theme.isLight(theme.code)
            ? ["keyword": "cf222e", "title": "8250df", "constant": "0550ae", "string": "0a3069", "builtin": "953800", "comment": comment, "tag": "116329", "bullet": "6f5300"]
            : ["keyword": "ff7b72", "title": "d2a8ff", "constant": "79c0ff", "string": "a5d6ff", "builtin": "ffa657", "comment": comment, "tag": "7ee787", "bullet": "f2cc60"]
    }
    static func syntaxStyle(_ theme: WorkspaceTheme) -> String {
        let c = syntaxColors(theme)
        func color(_ role: String) -> String { "#" + (c[role] ?? theme.color(.text)) }
        return """
        .hljs-keyword,.hljs-doctag,.hljs-template-tag,.hljs-template-variable,.hljs-type,.hljs-variable.language_,.hljs-meta .hljs-keyword{color:\(color("keyword"))}
        .hljs-title,.hljs-title.class_,.hljs-title.function_,.hljs-section{color:\(color("title"))}.hljs-section{font-weight:600}
        .hljs-attr,.hljs-attribute,.hljs-literal,.hljs-meta,.hljs-number,.hljs-operator,.hljs-variable,.hljs-selector-attr,.hljs-selector-class,.hljs-selector-id,.hljs-link{color:\(color("constant"))}
        .hljs-regexp,.hljs-string,.hljs-meta .hljs-string,.hljs-char.escape_{color:\(color("string"))}
        .hljs-built_in,.hljs-symbol{color:\(color("builtin"))}
        .hljs-comment,.hljs-code,.hljs-formula{color:\(color("comment"))}
        .hljs-name,.hljs-quote,.hljs-selector-tag,.hljs-selector-pseudo{color:\(color("tag"))}
        .hljs-bullet{color:\(color("bullet"))}.hljs-emphasis{font-style:italic}.hljs-strong{font-weight:600}
        .hljs-addition{color:#\(theme.color(.success))}.hljs-deletion{color:#\(theme.color(.danger))}
        """
    }

    // MARK: App-evaluated scripts (page JavaScript is off)

    /// j/k: highlights the next (`d` = 1) or previous (-1) block of changed lines,
    /// or thread in Comments, and scrolls it into view. With nothing highlighted it
    /// starts from the top of the window. Returns `{p, at}` for `o`, or `{end}`.
    public static func navScript(_ direction: Int) -> String {
        #"""
        ((d)=>{const all=[...document.querySelectorAll('[data-nav]')],ids=[],first={};
        for(const e of all){const k=e.dataset.nav;if(!(k in first)){first[k]=e;ids.push(k)}}
        if(!ids.length)return {end:true};
        let i=ids.indexOf(window.__ymuxNav||'');
        if(i<0){if(d>0){i=ids.findIndex(k=>first[k].getBoundingClientRect().top>=0);if(i<0)return {end:true}}
        else{i=-1;ids.forEach((k,n)=>{if(first[k].getBoundingClientRect().top<0)i=n});if(i<0)return {end:true}}}
        else{i+=d;if(i<0||i>=ids.length)return {end:true}}
        document.querySelectorAll('.cur').forEach(e=>e.classList.remove('cur'));
        const k=ids[i];all.forEach(e=>{if(e.dataset.nav===k)e.classList.add('cur')});window.__ymuxNav=k;
        first[k].scrollIntoView({block:'center'});return {p:first[k].dataset.p||'',at:first[k].dataset.at||''}})(
        """# + String(direction) + ")"
    }
    /// After a link to code: highlights the file's rows for lines `a`…`b` (head
    /// side) and scrolls to them. With `c`, the thread of that comment instead,
    /// opening the folded section it is in (#204). True when found.
    public static let revealBody = #"""
    if(s.t){document.querySelectorAll('.cur').forEach(e=>e.classList.remove('cur'));window.__ymuxNav='';scrollTo(0,0);return true}
    if(s.c){const t=document.getElementById('comment-'+s.c);if(!t)return false;
    for(let d=t.closest('details');d;d=d.parentElement&&d.parentElement.closest('details'))d.open=true;
    document.querySelectorAll('.cur').forEach(e=>e.classList.remove('cur'));window.__ymuxNav=t.dataset.nav||'';
    t.classList.add('cur');t.scrollIntoView({block:'center'});return true}
    const rows=[...document.querySelectorAll('section.file tr.r')].filter(r=>r.dataset.p===s.p&&r.dataset.n!==''&&+r.dataset.n>=s.a&&+r.dataset.n<=s.b);
    if(!rows.length)return false;
    document.querySelectorAll('.cur').forEach(e=>e.classList.remove('cur'));window.__ymuxNav='';
    rows.forEach(r=>r.classList.add('cur'));rows[0].scrollIntoView({block:'center'});return true;
    """#
    /// e: the link that shows the collapsed change highlighted (or, with nothing
    /// highlighted, the first one in view), or collapses the opened one again.
    public static let expandScript = #"""
    (()=>{const c=document.querySelector('.cur');let e=c&&(c.closest('[data-expand]')||c.closest('[data-collapse]'));
    if(!e)for(const x of document.querySelectorAll('[data-expand]')){const r=x.getBoundingClientRect();if(r.bottom>0&&r.top<innerHeight){e=x;break}}
    return e?(e.dataset.expand||e.dataset.collapse):null})()
    """#
    /// o: the highlighted block's file and head line, else the first block's.
    public static let openScript = #"""
    (()=>{const k=window.__ymuxNav;let e=null;for(const x of document.querySelectorAll('[data-nav]')){if(k?x.dataset.nav===k&&x.dataset.at:x.dataset.at&&x.dataset.p){e=x;break}}
    return e&&e.dataset.p?{p:e.dataset.p,at:e.dataset.at}:null})()
    """#
    /// Before a re-render: scroll, each comment box's text, the focused box and
    /// its selection, the highlighted block and the opened collapsed sections.
    public static let snapshotScript = #"""
    (()=>{const d={};document.querySelectorAll('textarea[id^="draft-"]').forEach(t=>{d[t.id.slice(6)]=t.value});
    const a=document.activeElement;let f=null;
    if(a&&a.tagName==='TEXTAREA'&&a.id.startsWith('draft-'))f={id:a.id.slice(6),s:a.selectionStart,e:a.selectionEnd};
    return {y:window.scrollY,d:d,f:f,n:window.__ymuxNav||'',o:[...document.querySelectorAll('details[id][open]')].map(e=>e.id)}})()
    """#
    /// Before opening a diff gap (`href`): the first visible code row after it,
    /// identified within its file section so it can be found in the new HTML.
    public static let gapAnchorBody = #"""
    const link=[...document.querySelectorAll('section.file tr.gap a')].find(a=>a.href===href);
    const gap=link?.closest('tr');
    if(!gap||gap.getBoundingClientRect().top>=innerHeight)return null;
    for(const row of document.querySelectorAll('section.file table.diff tr.r')){
        if(!(gap.compareDocumentPosition(row)&Node.DOCUMENT_POSITION_FOLLOWING))continue;
        const rect=row.getBoundingClientRect();
        if(rect.top>=innerHeight)break;
        const file=row.closest('section.file');
        const header=file.querySelector('.fh');
        if(rect.bottom<=Math.max(0,header?.getBoundingClientRect().bottom??0))continue;
        const side=row.dataset.n?'n':'o',line=row.dataset[side];
        if(line)return {file:file.id,side,line,top:rect.top};
    }
    return null;
    """#
    /// After a re-render, with argument `s` (a snapshot, plus `focus` for a new
    /// box): puts back the text, opened sections, focus, highlighted block and scroll.
    public static let restoreBody = #"""
    for(const id in (s.d||{})){const t=document.getElementById('draft-'+id);if(t&&!t.readOnly)t.value=s.d[id]}
    for(const id of (s.o||[])){const e=document.getElementById(id);if(e&&e.tagName==='DETAILS')e.open=true}
    if(s.n){window.__ymuxNav=s.n;document.querySelectorAll('[data-nav]').forEach(e=>{if(e.dataset.nav===s.n)e.classList.add('cur')})}
    const a=s.gapAnchor;
    const row=a&&document.getElementById(a.file)?.querySelector('table.diff tr.r[data-'+a.side+'="'+a.line+'"]');
    if(row)window.scrollTo(0,window.scrollY+row.getBoundingClientRect().top-a.top);
    else if(s.y)window.scrollTo(0,s.y);
    const f=s.focus?{id:s.focus}:s.f;
    if(f){const t=document.getElementById('draft-'+f.id);if(t){t.focus({preventScroll:!!(row||s.y)&&!s.focus});
    if(f.s!==undefined)t.setSelectionRange(f.s,f.e);else {
    const at=t.dataset.caret===undefined?t.value.length:+t.dataset.caret;t.setSelectionRange(at,at);
    if(t.dataset.caret!==undefined){
    const line=t.value.slice(0,at).split('\n').length-1;const height=parseFloat(getComputedStyle(t).lineHeight);
    if(line*height>=t.clientHeight)t.scrollTop=Math.max(0,(line-2)*height);
    }}
    if(s.focus)document.getElementById('composer-'+f.id)?.scrollIntoView({block:'nearest'})}}
    return true;
    """#
    /// ⌘↩ in a comment box: the focused box's draft ID and text.
    public static let focusedDraftScript = #"""
    (()=>{const a=document.activeElement;if(!a||a.tagName!=='TEXTAREA'||!a.id.startsWith('draft-'))return null;return {d:a.id.slice(6),t:a.value}})()
    """#
    /// ⌘⇧P switches the focused new comment, or the only available box
    /// when focus is elsewhere in the page.
    public static let commentModeDraftScript = #"""
    (()=>{
        const active=document.activeElement;
        const composer=active?.closest('.composer');
        const selector='.composer:not(.posting) .ca:not([hidden]) .mode a';
        let choice=composer?.querySelector('.ca:not([hidden]) .mode a');
        if(!composer&&!active?.closest('.inline-edit')){
            const visible=Array.from(document.querySelectorAll(selector)).filter(a=>a.getClientRects().length);
            if(visible.length===1)choice=visible[0];
        }
        const t=choice?.closest('.composer').querySelector('textarea');
        if(!t||t.readOnly)return null;
        t.focus({preventScroll:true});
        return t.id.slice(6);
    })()
    """#
    /// Escape shows the prompt in place, or returns the draft to cancel. File
    /// edits have their own confirmation and still go straight to Swift.
    public static let escapeDraftScript = #"""
    (()=>{
        const active=document.activeElement;
        const row=active?.closest('.discard-confirm');
        const t=row?row.parentElement.querySelector('textarea'):active;
        if(t?.tagName!=='TEXTAREA'||!t.id.startsWith('draft-'))return null;
        if(t.readOnly)return {};
        const prompt=t.closest('.composer')?.querySelector('.discard-confirm');
        const text=t.value.trim();
        if(prompt?.hidden&&text&&text!==t.dataset.original?.trim()){
            const actions=prompt.previousElementSibling,keep=prompt.querySelector('.keep-editing');
            keep.onclick=()=>{actions.hidden=false;prompt.hidden=true;t.focus();return false};
            actions.hidden=true;prompt.hidden=false;keep.focus();
            return {};
        }
        return {d:t.id.slice(6),t:t.value};
    })()
    """#
    /// A comment box's text, read when its send or cancel link is clicked.
    public static func draftTextScript(_ id: String) -> String {
        "(()=>{const t=document.getElementById(" + jsonText("draft-" + id) + ");return t?t.value:null})()"
    }
    /// Pasted or attached files' Markdown (#256), with arguments `d` (a draft ID,
    /// or empty for the focused box) and `s` (the text): inserted at the box's
    /// selection as typing would be, so Undo takes it back. Returns the draft ID,
    /// or null when there is no box to put it in.
    public static let insertDraftTextBody = #"""
    const a=document.activeElement;
    const t=d?document.getElementById('draft-'+d):(a&&a.tagName==='TEXTAREA'&&a.id.startsWith('draft-')?a:null);
    if(!t||t.readOnly)return null;
    if(document.activeElement!==t)t.focus({preventScroll:true});
    if(!document.execCommand('insertText',false,s))t.setRangeText(s,t.selectionStart,t.selectionEnd,'end');
    return t.id.slice(6);
    """#

    /// The widest the page's prose runs: step explanations, the summary, comments and
    /// comment boxes (also those in the diff). Code isn't capped: file sections, their
    /// diff tables and diagrams take the window's width (#258).
    static let proseWidth = 1100

    static func style(_ theme: WorkspaceTheme) -> String {
        let border = theme.color(.border), muted = theme.color(.mutedText), secondary = theme.color(.secondaryText)
        let add = theme.color(.addedLine), del = theme.color(.removedLine)
        let addSign = theme.color(.success), delSign = theme.color(.danger), attention = theme.color(.attention)
        return """
        main>*,tr.threadrow td>*{max-width:\(proseWidth)px}main>section.file,main>figure.diagram,main>.footer{max-width:none}.meta,.kicker{color:#\(secondary);font-size:.857rem}.kicker{margin-bottom:-6px}.changed{color:#\(attention)}
        .error{border:1px solid #\(theme.color(.danger));border-radius:8px;padding:10px 14px;margin-bottom:14px}
        .note,.revision{border-left:3px solid #\(attention);padding:6px 12px;margin:12px 0;background:#\(theme.surface);border-radius:4px}
        .revision{border-left-color:#\(theme.accent)}
        a.button{display:inline-block;border:1px solid #\(border);border-radius:6px;padding:3px 12px;margin:6px 8px 6px 0;color:#\(theme.color(.text));font-size:.857rem}
        .viewed{margin:12px 0;font-size:.929rem}.footer{border-top:1px solid #\(border);margin-top:24px;padding-top:8px}
        ol.steps li,ul.versions li{margin:3px 0}.warnings li{color:#\(secondary)}
        ul.filelist{list-style:none;padding-inline-start:0}.filelist a{display:block;padding:3px 8px}
        section.file{border:1px solid #\(border);border-radius:8px;margin:16px 0;overflow:clip;background:#\(theme.code)}
        .fh{display:flex;gap:10px;align-items:baseline;flex-wrap:wrap;padding:7px 12px;background:#\(theme.raised);font-size:.857rem;position:sticky;top:0;z-index:3;border-bottom:1px solid #\(border)}.fh a.tog{flex:none;width:1.4em;margin:0 -4px 0 -6px;text-align:center;border-radius:4px;color:#\(secondary);text-decoration:none}.fh a.tog:hover{background:#\(border);color:#\(theme.color(.text))}
        .fh .path{font:600 .857rem ui-monospace,monospace;color:#\(theme.color(.text))}.fh .links{margin-left:auto;display:flex;gap:12px}
        .editfile.disabled,.edithere.disabled{color:#\(muted);cursor:default}
        .edithere{display:inline-block;padding:0 4px;margin-right:3px;font-size:1rem;line-height:1}
        a.edithere{opacity:.4}tr:hover a.edithere,a.edithere:focus{opacity:1}
        table.diff .inline-edit td{padding:0;background:#\(theme.surface)}
        .inline-edit td>div{contain:inline-size;padding:8px 12px;border-block:1px solid #\(theme.accent);font:.857rem -apple-system,sans-serif}
        .inline-edit-title,.inline-edit-actions{display:flex;align-items:center;justify-content:space-between;gap:12px}
        .inline-edit-title label{font-weight:600;color:#\(secondary)}
        .inline-edit-actions{justify-content:flex-end;margin-top:6px}
        .inline-edit-actions a.button{margin:0;background:#\(theme.raised)}
        .inline-edit textarea{display:block;box-sizing:border-box;width:100%;margin-top:6px;border:1px solid #\(border);border-radius:4px;padding:5px 8px;resize:vertical;background:#\(theme.code);color:#\(theme.color(.text));font:.857rem/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;tab-size:\(tabSize)}
        .inline-edit textarea:focus{outline:1px solid #\(theme.accent)}
        .inline-edit-problem{margin-top:6px;color:#\(attention)}
        .filenote{padding:8px 12px;color:#\(secondary);font-size:.857rem}
        table.diff{border-collapse:collapse;width:100%;font:.857rem/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;tab-size:\(tabSize)}
        table.diff td{border:0;padding:0 6px;vertical-align:top}
        td.ln{width:1%;min-width:3.2em;text-align:right;color:#\(muted);user-select:none;-webkit-user-select:none;white-space:nowrap}
        td.ln a{color:#\(muted)}td.ln a:hover{color:#\(theme.color(.link))}
        td.sg{width:1%;user-select:none;-webkit-user-select:none;color:#\(muted)}td.cd{white-space:pre-wrap;overflow-wrap:anywhere;width:96%}
        table.diff td.cd{--h:min(var(--i,0ch),round(down,25vw,\(tabSize)ch));padding-left:calc(6px + var(--h));text-indent:calc(-1*var(--h))}
        td.tg{width:1%;white-space:nowrap;text-align:right;font:.786rem -apple-system,sans-serif;color:#\(muted);user-select:none;-webkit-user-select:none}
        td.tg .remote-vscode{display:inline-block;margin-right:6px}
        tr.add td.cd,tr.add td.sg{background:#\(add)}tr.del td.cd,tr.del td.sg{background:#\(del)}
        tr.add td.sg{color:#\(addSign)}tr.del td.sg{color:#\(delSign)}
        tr.dim td.cd,tr.dim td.sg{opacity:.45}tr.dim td.tg a{font-weight:600}
        table.diff.split td.cd{width:50%;--h:min(var(--i,0ch),round(down,12vw,\(tabSize)ch))}table.diff.split td.ln.sr{border-left:1px solid #\(border)}
        td.cd.add,td.sg.add{background:#\(add)}td.cd.del,td.sg.del{background:#\(del)}td.sg.add{color:#\(addSign)}td.sg.del{color:#\(delSign)}
        td.cd.dim,td.sg.dim{opacity:.45}td.tg.dim a{font-weight:600}table.diff.split td.nil{background:#\(WorkspaceTheme.mix(muted, theme.code, 0.18))}
        tr.gap td{text-align:center;padding:3px;background:#\(theme.surface);font:.786rem -apple-system,sans-serif}tr.gap.open td{text-align:left;padding-left:12px}
        tr.gap.folded td{text-align:left;padding:5px 12px}section.file.folded .fh{border-bottom:1px solid #\(border)}.foldnote{padding:7px 12px;font-size:.857rem;background:#\(theme.surface)}
        tr.gap.folded.cur td,.foldnote.cur{box-shadow:inset 3px 0 0 #\(theme.color(.focus))}
        details.outdated{margin:16px 0}details.outdated>summary{list-style:none;cursor:pointer;font-weight:600;color:#\(secondary)}details.outdated>summary::-webkit-details-marker{display:none}
        details.outdated>summary::after{content:" ▸"}details.outdated[open]>summary::after{content:" ▾"}details.outdated>summary:hover{color:#\(theme.color(.text))}
        tr.threadrow td{padding:6px 12px 10px;background:#\(theme.background);font:1rem/1.5 -apple-system,sans-serif}
        tr.threadrow td>*{contain:inline-size}
        h3.uncommitted{color:#\(attention)}
        span.cr{color:#\(muted);font-size:.75em}
        .thread{border:1px solid #\(border);border-radius:10px;margin:12px 0;background:#\(theme.surface);overflow:hidden;font-size:.929rem}
        .thread.asked{border-color:#\(WorkspaceTheme.mix(attention, theme.surface, 0.55))}.thread.resolved{opacity:.7}
        .thread .where{padding:6px 12px;font-size:.857rem;color:#\(secondary);background:#\(theme.raised);border-bottom:1px solid #\(border)}
        .thread pre.quoted{margin:0;border-radius:0;font-size:.786rem;padding:6px 12px;max-height:14em;overflow:auto}
        .msg{position:relative;padding:10px 12px 8px 48px;border-top:1px solid #\(border)}.msg:first-of-type{border-top:0}
        .msg .av{position:absolute;left:12px;top:10px;width:26px;height:26px;border-radius:50%;display:flex;align-items:center;justify-content:center;font:600 .786rem/1 -apple-system,sans-serif;margin-top:1px}
        .msg.human{background:#\(WorkspaceTheme.mix(theme.accent, theme.surface, 0.1))}.msg.human .av{background:#\(theme.accent);color:#\(ink(on: theme.accent))}
        .msg.agent .av{background:#\(theme.raised);color:#\(theme.color(.text));box-shadow:inset 0 0 0 1px #\(WorkspaceTheme.mix(theme.color(.text), theme.surface, 0.3))}
        .msg.asks{box-shadow:inset 3px 0 0 #\(attention);background:#\(WorkspaceTheme.mix(attention, theme.surface, theme.attentionPanelOpacity(over: theme.surface).fill))}
        .msg .by{display:flex;flex-wrap:wrap;align-items:baseline;gap:2px 8px;font-size:.857rem;color:#\(secondary)}.msg .by .who{font-weight:650;color:#\(theme.color(.text))}
        .msg.human .by .who{color:#\(theme.accent)}.msg .by .model{color:#\(secondary)}.msg .by .when{color:#\(muted)}.msg .by .commit code{font-size:.786rem}
        .msg .md{margin-top:2px}.md.text .tb{position:relative}.md.text .tb>.tl{position:absolute;left:-1.5em;top:.35em;width:1.2em;text-align:center;border-radius:4px;font-weight:600;line-height:1.3;opacity:0;background:#\(theme.accent);color:#\(ink(on: theme.accent))}.md.text li.tb>.tl{left:-2.7em}.md.text .tb:hover>.tl,.md.text .tb>.tl:focus{opacity:1;text-decoration:none}.md.text .tthreads{margin:6px 0 10px}.msg .md p{margin:.3em 0}
        .pill{border:1px solid #\(border);border-radius:9px;padding:0 7px;font-size:.786rem;color:#\(secondary)}.pill.open{border-color:#\(muted)}.pill.replied{border-color:#\(theme.color(.link));color:#\(theme.color(.link))}
        .pill.asked{background:#\(attention);border-color:#\(attention);color:#\(ink(on: attention));font-weight:650}
        .pill.kind.issue{border-color:#\(attention);color:#\(attention);font-weight:650}.pill.kind.question{border-color:#\(theme.color(.link));color:#\(theme.color(.link))}.pill.adopted{border-color:#\(muted)}.pill.held{border-color:#\(muted);border-style:dashed}.pill.posted{border-color:#\(theme.color(.success));color:#\(theme.color(.success))}.pill.proofreading{border-color:#\(theme.color(.link));color:#\(theme.color(.link));border-style:dashed}
        .thread.held{border-style:dashed}.composer .mode{display:inline-flex;flex:none;border:1px solid #\(border);border-radius:6px;overflow:hidden;font-size:.786rem}
        .composer .mode>*{padding:2px 9px;white-space:nowrap}.composer .mode>a{color:#\(secondary)}.composer .mode>a:hover{text-decoration:none;color:#\(theme.color(.text))}
        .composer .mode .on{background:#\(theme.color(.selection));color:#\(theme.color(.text));font-weight:600}
        .thread.agent{border-color:#\(WorkspaceTheme.mix(theme.color(.link), theme.surface, 0.6))}
        .tc{display:flex;gap:14px;padding:6px 12px 8px 48px;font-size:.857rem;border-top:1px solid #\(border)}
        tr.cur td.ln:first-child{box-shadow:inset 3px 0 0 #\(theme.color(.focus))}tr.cur td.cd,tr.cur td.sg{background-image:linear-gradient(#\(theme.color(.focus))26,#\(theme.color(.focus))26)}
        .thread.cur{box-shadow:0 0 0 2px #\(theme.color(.focus))}
        .composer{border:1px solid #\(border);border-radius:8px;background:#\(theme.surface);margin:8px 0;padding:8px 10px;font:.929rem/1.5 -apple-system,sans-serif}
        .composer .ch{font-size:.857rem;color:#\(secondary);margin-bottom:6px}.composer pre.quoted{margin:0 0 8px;font-size:.786rem;padding:6px 10px}
        .composer textarea{display:block;width:100%;min-height:5.5em;resize:vertical;box-sizing:border-box;background:#\(theme.code);color:#\(theme.color(.text));border:1px solid #\(border);border-radius:6px;padding:7px 9px;font:inherit;line-height:1.5}
        .composer textarea:focus{outline:none;border-color:#\(theme.color(.focus));box-shadow:0 0 0 1px #\(theme.color(.focus))}
        .composer .ca{display:flex;flex-wrap:wrap;gap:6px 10px;align-items:center;justify-content:flex-end;margin-top:6px}.composer .ca .muted{flex:1 1 200px;font-size:.786rem}
        .composer .ca[hidden]{display:none}.composer .discard-confirm .discard{color:#\(theme.color(.danger))}
        .composer .ca a.button,.composer .send{margin:0;white-space:nowrap;flex:none}.composer .send{display:inline-block;font:600 .857rem -apple-system,sans-serif;border-radius:6px;padding:4px 14px;border:1px solid #\(theme.color(.focus));background:#\(theme.color(.focus));color:#\(theme.background);cursor:pointer}
        .composer .send:hover{text-decoration:none}.composer .send.sending{opacity:.6}.composer.posting{opacity:.75}.composer .cerr{color:#\(theme.color(.danger));font-size:.857rem;margin-top:6px}
        .thread .tr{padding:4px 12px 0}
        .thread.folded a.fold{display:flex;align-items:baseline;gap:8px;padding:6px 12px;font-size:.857rem;color:#\(secondary);text-decoration:none}
        .thread.folded a.fold::before{content:"▸";color:#\(muted)}.thread.folded a.fold:hover .ex{color:#\(theme.color(.text))}
        .thread.folded .pill,.thread.folded .who{flex:none;white-space:nowrap}.thread.folded .who{font-weight:650}.thread.folded .ex{flex:1 1 auto;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.thread.folded .n{flex:none;color:#\(muted)}
        a.codelink code{color:#\(theme.color(.link))}a.codelink:hover code{text-decoration:underline}
        .commitdiff{margin:6px 0 2px;font-size:.857rem}.commitdiff>a{color:#\(secondary)}.commitdiff>a:hover{color:#\(theme.color(.text))}
        .cdiff{border:1px solid #\(border);border-radius:6px;overflow:hidden;margin-top:6px;background:#\(theme.code)}.cdf{padding:4px 10px;background:#\(theme.raised);font:600 .786rem ui-monospace,monospace}
        .cdiff table.diff{font-size:.786rem}
        img.media,video.media{display:block;max-width:100%;max-height:70vh;height:auto;margin:12px 0 4px;border-radius:7px;border:1px solid #\(border);background:#\(theme.code)}
        .md .caption{display:block;font-size:.786rem;color:#\(secondary);margin-bottom:10px}
        figure.diagram{margin:16px 0}.rd-wrap{overflow-x:auto}figure.diagram figcaption{font-size:.786rem;color:#\(secondary);margin-top:4px}
        svg.rd{display:block;font:13px -apple-system,BlinkMacSystemFont,sans-serif}
        .rd-node rect{fill:#\(theme.raised);stroke:#\(border);stroke-width:1.2}.rd-node text{fill:#\(theme.color(.text))}
        .rd-new rect{fill:#\(WorkspaceTheme.mix(theme.color(.success), theme.background, 0.14));stroke:#\(addSign)}
        .rd-changed rect{fill:#\(WorkspaceTheme.mix(theme.color(.attention), theme.background, 0.14));stroke:#\(attention)}
        .rd-existing rect{fill:#\(theme.surface);stroke:#\(muted);stroke-dasharray:4 3}
        .rd-external rect{fill:none;stroke:#\(muted);stroke-dasharray:2 3}.rd-external text{fill:#\(secondary)}
        .rd-linked{cursor:pointer}.rd-linked:hover rect{stroke:#\(theme.color(.link));stroke-width:2}text.rd-step{fill:#\(theme.color(.link));font-size:11px}
        .rd-edge{fill:none;stroke:#\(muted);stroke-width:1.3}.rd-head{fill:#\(muted)}
        .rd-elabel rect{fill:#\(theme.background);opacity:.92}.rd-elabel text{fill:#\(secondary);font-size:11px}
        .rd-group rect{fill:#\(theme.surface);fill-opacity:.55;stroke:#\(border)}.rd-group text{fill:#\(secondary);font-size:11px;font-weight:600}
        .rd-key{display:inline-block;width:10px;height:10px;border-radius:3px;border:1.5px solid #\(border);margin-right:4px;vertical-align:-1px}
        .rd-key.rd-new{background:#\(WorkspaceTheme.mix(theme.color(.success), theme.background, 0.14));border-color:#\(addSign)}
        .rd-key.rd-changed{background:#\(WorkspaceTheme.mix(theme.color(.attention), theme.background, 0.14));border-color:#\(attention)}
        .rd-key.rd-existing{border-style:dashed;border-color:#\(muted)}.rd-key.rd-external{border-style:dotted;border-color:#\(muted)}
        """ + syntaxStyle(theme)
    }
}
