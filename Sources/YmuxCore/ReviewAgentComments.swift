import Foundation

/// The lead's own comments on someone else's PR (#195), sent with
/// `ymux_save_review_guide(comments: […])`. Each is on lines of a changed file
/// (new lines at head, or removed lines) or on a whole step, and is a question,
/// an issue or a nit. They join the reviewer's comments in the same threads.
public struct ReviewCommentInput: Equatable, Sendable {
    public var step: Int?
    public var file: String?
    public var start: Int?
    public var end: Int?
    /// "new" or "old" (the tool says "removed").
    public var side: String
    public var kind: String
    public var text: String
    /// Its number in the tool's list, for error messages.
    public var position = 0
    public init(step: Int? = nil, file: String? = nil, start: Int? = nil, end: Int? = nil, side: String = "new", kind: String, text: String) {
        self.step = step; self.file = file; self.start = start; self.end = end; self.side = side; self.kind = kind; self.text = text
    }

    /// Reads the tool's `comments` array. Shape errors are listed, one per
    /// comment, with the save's other errors; nothing is saved while any remain.
    public static func parse(_ value: Any?) -> (inputs: [ReviewCommentInput], errors: [String]) {
        guard let value, !(value is NSNull) else { return ([], []) }
        guard let items = value as? [Object] else { return ([], ["comments must be an array of {kind, text, step, file, lines, side} objects"]) }
        var inputs: [ReviewCommentInput] = [], errors: [String] = []
        for (index, item) in items.enumerated() {
            let label = "Comment \(index + 1)"
            let kind = (item["kind"] as? String)?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
            let text = (item["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var problems: [String] = []
            if !ReviewComment.kinds.contains(kind) { problems.append("kind must be one of " + ReviewComment.kinds.joined(separator: ", ")) }
            if text.isEmpty || text.count > ReviewGuides.commentLimit { problems.append("text must contain 1–\(ReviewGuides.commentLimit) characters") }
            if let step = item["step"], !(step is Int) { problems.append("step must be a step number") }
            let file = (item["file"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            if item["file"] != nil, !(item["file"] is String) { problems.append("file must be a path relative to the checkout") }
            var start: Int?, end: Int?
            if let lines = item["lines"] {
                if let n = lines as? Int { start = n; end = n }
                else if let text = lines as? String, let range = Self.range(text) { start = range.lowerBound; end = range.upperBound }
                else { problems.append("lines must be a line number or \"start-end\", such as \"12-14\"") }
            }
            let sideText = (item["side"] as? String)?.lowercased() ?? "new"
            let side = ["removed", "old"].contains(sideText) ? "old" : sideText == "new" ? "new" : ""
            if side.isEmpty { problems.append("side must be new (the default) or removed") }
            if file != nil, item["lines"] == nil { problems.append("a comment on a file needs lines; for the whole step, omit file and give step") }
            if file == nil, item["lines"] != nil { problems.append("lines need file") }
            if file == nil, item["step"] == nil { problems.append("give file and lines, or step for a comment on a whole step") }
            guard problems.isEmpty else { errors.append(label + ": " + problems.joined(separator: "; ")); continue }
            var input = ReviewCommentInput(step: item["step"] as? Int, file: file, start: start, end: end, side: side, kind: kind, text: text)
            input.position = index + 1
            inputs.append(input)
        }
        return (inputs, errors)
    }
    static func range(_ text: String) -> ClosedRange<Int>? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...2).contains(parts.count), let start = Int(parts[0]), let end = Int(parts.last!), start >= 1, end >= start else { return nil }
        return start...end
    }
}

extension ReviewGuides {
    /// An agent comment checked against the diff: its anchor (nil for a step
    /// comment) and, for a line comment, the changed row it is on, if any, so
    /// its step can be found once the steps are saved.
    public struct PlacedCommentInput: Sendable {
        public var input: ReviewCommentInput
        public var anchor: ReviewAnchor?
        public var unit: (number: Int, line: Int)?
    }

    /// Checks agent comments against the diff at `head`: the file must be in the
    /// diff, new lines must exist in it at head, removed lines must all be lines
    /// the diff removes, and a step number must be one of the `stepCount` steps.
    /// Returns every problem rather than stopping at the first.
    public static func placeComments(_ inputs: [ReviewCommentInput], stepCount: Int, diff: ReviewDiff, head: String, headLines: (String) -> [String]?) -> (placed: [PlacedCommentInput], errors: [String]) {
        var placed: [PlacedCommentInput] = [], errors: [String] = []
        for (index, input) in inputs.enumerated() {
            let label = "Comment \(input.position > 0 ? input.position : index + 1)"
            if let step = input.step, !(1...max(1, stepCount)).contains(step) || stepCount == 0 { errors.append(label + ": there is no step \(step)"); continue }
            guard let path = input.file, let start = input.start, let end = input.end else { placed.append(PlacedCommentInput(input: input, anchor: nil, unit: nil)); continue }
            let lineLabel = start == end ? "line \(start)" : "lines \(start)-\(end)"
            if input.side == "new" {
                guard let file = diff.files.first(where: { $0.path == path }) else {
                    errors.append(label + ": \(path) isn't changed in this diff; comment on a changed file, or on a whole step"); continue
                }
                guard let lines = headLines(path), end <= lines.count else {
                    errors.append(label + ": \(path) has no \(lineLabel) at head" + (file.binary ? " (it is binary)" : "")); continue
                }
                let anchor = ReviewAnchor(file: path, side: "new", start: start, end: end, head: head, lines: Array(lines[(start - 1)..<end]))
                let row = file.rows(newLines: nil).first { $0.kind == .added && $0.newLine.map((start...end).contains) == true }
                placed.append(PlacedCommentInput(input: input, anchor: anchor, unit: row.flatMap { r in r.unit.flatMap { u in r.unitLine.map { (u, $0) } } }))
            } else {
                guard let file = diff.files.first(where: { ($0.oldPath ?? $0.path) == path || $0.path == path }) else {
                    errors.append(label + ": \(path) isn't changed in this diff"); continue
                }
                let rows = file.rows(newLines: nil).filter { $0.kind == .removed }
                var removed: [Int: ReviewRow] = [:]
                for row in rows { if let n = row.oldLine { removed[n] = row } }
                guard (start...end).allSatisfy({ removed[$0] != nil }) else {
                    errors.append(label + ": removed \(lineLabel) of \(path) aren't all lines this diff removes (old line numbers, as in the diff's -start,count)"); continue
                }
                let anchor = ReviewAnchor(file: path, side: "old", start: start, end: end, head: head, lines: (start...end).map { removed[$0]!.text })
                let first = removed[start]!
                placed.append(PlacedCommentInput(input: input, anchor: anchor, unit: first.unit.flatMap { u in first.unitLine.map { (u, $0) } }))
            }
        }
        return (placed, errors)
    }

    /// The agent comments of a saved version: a line comment belongs to the step
    /// named, else the step holding its first changed line, else none (Comments).
    public static func agentComments(_ placed: [PlacedCommentInput], version: ReviewGuideVersion, diff: ReviewDiff, authorID: String, authorName: String?, now: Date) -> [ReviewComment] {
        let assignment = assign(version, to: diff, head: version.head)
        return placed.map { item in
            var stepID = item.input.step.flatMap { version.steps.indices.contains($0 - 1) ? version.steps[$0 - 1].id : nil }
            if stepID == nil, let unit = item.unit, let index = assignment.step(of: unit.number, line: unit.line) { stepID = version.steps[index].id }
            var comment = ReviewComment(version: version.number, stepID: stepID, anchor: item.anchor, authorID: authorID, body: item.input.text, createdAt: now)
            comment.authorName = authorName; comment.kind = item.input.kind
            return comment
        }
    }
}

extension ReviewGuide {
    /// The page's Fetch: for someone else's PR (#195) the PR's head, which a clean
    /// detached checkout then follows; otherwise the branch's upstream, without
    /// changing the checkout. Runs git (with network calls); call it off the main thread.
    public func fetch() throws -> String {
        let repo = try ReviewRepository.open(worktree)
        guard let pr = pullRequest else { return try repo.fetchUpstream() }
        guard let remote = pr.remote ?? pr.repository.flatMap(repo.remote(for:)) else {
            return "No remote of this checkout is the repository of \(pr.url), so ymux can't fetch PR #\(pr.number)."
        }
        return try repo.fetchPullRequest(number: pr.number, remote: remote, known: Set(versions.map(\.head)))
    }
}
