import Foundation

/// A goal's guided review of one git checkout (#188): the agent-written guide's
/// versions, the reviewer's comments and replies, and which steps the reviewer
/// has viewed. Stored on the goal in ymux, never in the repository.
public struct ReviewGuide: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var goalID: String
    /// The checkout's top-level folder.
    public var worktree: String
    public var versions: [ReviewGuideVersion] = []
    public var comments: [ReviewComment] = []
    /// Step ID ("summary" for the summary) → the content fingerprint the reviewer
    /// marked viewed. A step whose content changed since shows as unviewed.
    public var viewed: [String: String] = [:]
    /// When the reviewer last asked the lead to update the guide; cleared by a new version.
    public var updateRequestedAt: Date?
    /// Set when the checkout is someone else's pull request under review (#195):
    /// the lead reviews it and comments, and doesn't change its code.
    public var pullRequest: ReviewPullRequest?
    /// When the reviewer marked the review done (#309; "removed from the list" in #248): its
    /// sidebar item goes away and its unread mark clears. The reviewer can bring it back
    /// manually or by opening a link. A reply that asks the reviewer to answer, or a version
    /// with a changed set of diff unit keys or a new agent question, also clears done (#370).
    /// While done, later unread marks appear only on the review in the goal's Reviews tab.
    public var removedAt: Date?
    /// When the reviewer hid the review from the sidebar (#323): not ready to review yet, or
    /// read and kept for reference. Unlike done (`removedAt`), only they bring it back, from
    /// the goal's Reviews tab or the review's page: a new version or an agent reply keeps it
    /// hidden, and its unseen mark stays on the review (the Reviews tab shows it) without
    /// counting toward the goal's. Their view: outside the goal's revision, not shown to agents.
    public var hiddenAt: Date?
    /// When the oldest agent reply or guide version in this review that the user hasn't seen
    /// arrived (#309); nil once they've looked at the review. The review's sidebar item and
    /// the Reviews tab show it. The goal's `unseenReplyAt` is the earliest of its listed guides'
    /// marks, for clients that know only that one (the phone, a Mac before #309).
    /// Not part of the goal's revision.
    public var unseenAt: Date?
    /// The lead's short name for the review (#320): what the change does, from
    /// `ymux_save_review_guide`'s `title`. A version saved without one keeps it.
    public var title: String?
    /// The reviewer's own name for it (#320), which wins over the lead's until they reset it.
    /// Their view, like `removedAt`: outside the goal's revision, and agents don't see it.
    public var userTitle: String?
    /// The repository's name (#326), which the automatic name starts with: its main checkout's
    /// folder, shared by every linked worktree (`ReviewRepository.repositoryName()`). Recorded
    /// when the lead saves a version, or once at launch for a guide saved before; nil while
    /// unknown (a removed checkout, or a remote host from before #326).
    public var repository: String?
    public var createdAt = Date()
    public var updatedAt = Date()
    public init(goalID: String, worktree: String) { self.goalID = goalID; self.worktree = worktree }
    public var latest: ReviewGuideVersion? { versions.last }
    public func version(_ number: Int?) -> ReviewGuideVersion? { number.flatMap { n in versions.first { $0.number == n } } ?? latest }
    public var link: String { "ymux://review?guide=" + id }
    public func comment(_ id: String) -> ReviewComment? { comments.first { $0.id == id } }
    /// In the sidebar under its goal (#309): neither marked done nor hidden (#323).
    public var isListed: Bool { removedAt == nil && hiddenAt == nil }
    /// The goal's Reviews tab label (#324): "Reviews (N)" for N reviews not marked done, hidden
    /// ones included (hiding isn't finishing), plain "Reviews" when every one is done.
    public static func tabTitle(_ guides: [ReviewGuide]?) -> String {
        let count = (guides ?? []).filter { $0.removedAt == nil }.count
        return count > 0 ? "Reviews (\(count))" : "Reviews"
    }
}

/// What a review is called (#320) in the sidebar, the window title and menus.
extension ReviewGuide {
    /// The reviewer's name, exactly as they typed it, else `automaticName`.
    public var name: String { userTitle ?? automaticName }
    /// The name without the reviewer's: `<repository>: <description>` (#326), where the
    /// description is the lead's title, else the first step's title of the latest version (an
    /// action, short by the writing guide's rules, and kept by revisions), else `checkout`.
    /// Without a known repository, the description alone.
    public var automaticName: String {
        Self.automaticName(title: title, firstStep: latest?.steps.first?.title, worktree: worktree, branch: latest?.branch, repository: repository)
    }
    static func automaticName(title: String?, firstStep: String?, worktree: String, branch: String?, repository: String?) -> String {
        prefixed(description(title: title, firstStep: firstStep, worktree: worktree, branch: branch), repository: repository)
    }
    static func description(title: String?, firstStep: String?, worktree: String, branch: String?) -> String {
        if let title { return title }
        if let firstStep { let name = normalizedName(firstStep); if !name.isEmpty { return name } }
        return checkout(worktree: worktree, branch: branch)
    }
    /// `<repository>: <description>`, unless the repository is unknown or the description
    /// already starts with that prefix (a lead that wrote it into its title), in any case.
    static func prefixed(_ description: String, repository: String?) -> String {
        let repository = normalizedName(repository ?? "")
        guard !repository.isEmpty else { return description }
        let prefix = repository + ": "
        return description.lowercased().hasPrefix(prefix.lowercased()) ? description : prefix + description
    }
    /// The repository's name from git's common directory (`git rev-parse --git-common-dir`,
    /// absolute): the folder holding `.git` for a normal repository and all its linked
    /// worktrees, a bare repository's folder without `.git`, a submodule's name under
    /// `.git/modules`. Nil when there's no name to take.
    public static func repositoryName(commonDirectory: String) -> String? {
        guard commonDirectory.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: commonDirectory).standardizedFileURL
        let folder = url.lastPathComponent == ".git" ? url.deletingLastPathComponent().lastPathComponent : url.lastPathComponent
        let name = folder.hasSuffix(".git") ? String(folder.dropLast(4)) : folder
        return name.isEmpty || name == "/" ? nil : name
    }
    /// The checkout's folder and the latest version's branch, as reviews were named before
    /// #320; the row's tooltip and the page's header still show it.
    public var checkout: String { Self.checkout(worktree: worktree, branch: latest?.branch) }
    public static func checkout(worktree: String, branch: String?) -> String {
        let folder = worktree.lastIndex(of: "/").map { String(worktree[worktree.index(after: $0)...]) } ?? worktree
        return branch.map { folder + " · " + $0 } ?? folder
    }
    /// The longest name kept; a longer one is cut with an ellipsis.
    public static let nameLimit = 120
    /// About what a sidebar row shows: a longer title from the lead gets a warning.
    public static let nameAdvice = 50
    /// The reviewer's name after they rename it to `name`: none for nil, an empty name or the
    /// automatic name itself, so it follows the lead's title again. Any other name is kept as
    /// typed, without the repository prefix (#326): it's theirs.
    public func userTitle(for name: String?) -> String? {
        let name = Self.normalizedName(name ?? "")
        return name.isEmpty || name == automaticName ? nil : name
    }
    /// A name on one line: runs of whitespace and newlines become one space, trimmed, cut to
    /// `nameLimit`. Empty means none.
    public static func normalizedName(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count > nameLimit ? String(words.prefix(nameLimit - 1)) + "…" : words
    }
}

public struct ReviewGuideVersion: Codable, Equatable, Sendable {
    public var number: Int
    /// The merge base the diff starts from, and the name the agent gave for it.
    public var base: String
    public var baseRef: String?
    public var head: String
    public var branch: String?
    public var summary: String
    public var leastCertain: String
    public var notVerified: String
    public var steps: [ReviewStep]
    /// The soft warnings ymux returned when it was saved.
    public var warnings: [String] = []
    /// The diff's unit keys in diff order when it was saved, so carry-over can
    /// tell repeated identical changes apart (#188 review F7). Nil in versions
    /// saved before; the keys its steps reference are then used, unordered.
    public var unitKeys: [String]?
    var savedUnitKeys: [String] { unitKeys ?? Array(Set(steps.flatMap { $0.refs.map(\.unit) })).sorted() }
    /// Each line unit's surroundings when saved (`occurrenceContexts`), so a
    /// repeated identical change can be matched after the code changes.
    public var unitContexts: [String: String]?
    /// An optional picture of the changed components for the summary (round 2).
    public var diagram: ReviewDiagram?
    /// The lead's corrections to ymux's test-code detection (#448): a unit key, or
    /// "file:" and a changed file's path, → true for test code, false for code. They
    /// carry to later versions. Nil in versions saved before, or without marks.
    public var testMarks: [String: Bool]?
    /// The PR whose description was saved in a content step. Unlike the guide's
    /// pullRequest, this does not change how ymux treats the checkout.
    public var pullRequestDescriptionURL: String?
    public var authorID: String
    public var authorName: String?
    public var revises: Int?
    public var createdAt = Date()
    public func step(_ id: String) -> ReviewStep? { steps.first { $0.id == id } }
    public func stepNumber(_ id: String) -> Int? { steps.firstIndex { $0.id == id }.map { $0 + 1 } }
}

public struct ReviewStep: Codable, Equatable, Identifiable, Sendable {
    /// Kept when a revision continues a step (`previous_step`), so viewed marks
    /// and step comments carry over.
    public var id = UUID().uuidString
    public var title: String
    public var explanation: String
    public var revisionNote: String?
    public var refs: [ReviewRef]
    public var context: [ReviewContext] = []
    /// Changes shown collapsed until the reviewer opens them (round 4).
    public var collapsed: [ReviewCollapse]? = nil
    /// An optional picture of this step's components (round 4), drawn like the summary's.
    public var diagram: ReviewDiagram? = nil
    /// A content step (#417): only its Markdown, with no changed lines or context, such as an
    /// explainer video or the PR's description. The reviewer can comment on its source lines.
    public var isContent: Bool { refs.isEmpty && context.isEmpty }
    public var isPullRequestDescription: Bool? = nil
    var isLegacyPRDescription: Bool { isContent && isPullRequestDescription != true && title == ReviewPullRequestDescription.title }
    /// The explanation's source lines, which comments on a content step's text point at (#417).
    public var explanationLines: [String] { explanation.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") }
}

/// Units of a step (or the whole step) the agent asked to show collapsed, such
/// as a lock file or generated code, with its short reason. They still belong
/// to the step; only the page folds them.
public struct ReviewCollapse: Codable, Equatable, Sendable {
    /// Unit keys; empty when `all` is set.
    public var units: [String]
    public var all: Bool?
    public var reason: String?
    public init(units: [String], all: Bool? = nil, reason: String? = nil) { self.units = units; self.all = all; self.reason = reason }
}

/// A unit, or lines `start...end` of it, by unit key.
public struct ReviewRef: Codable, Equatable, Sendable {
    public var unit: String
    public var start: Int?
    public var end: Int?
    public init(unit: String, start: Int? = nil, end: Int? = nil) { self.unit = unit; self.start = start; self.end = end }
    public var isWhole: Bool { start == nil }
}

/// Unchanged code shown in a step for background, such as an existing caller.
public struct ReviewContext: Codable, Equatable, Sendable {
    public var file: String
    public var start: Int
    public var end: Int
    public var lines: [String]
}

/// Where a line comment points: lines of one side of a file at the head it was
/// written against, with their text so it can be found again after changes.
public struct ReviewAnchor: Codable, Equatable, Sendable {
    public var file: String
    /// "new" (the head side) or "old" (removed lines).
    public var side: String
    public var start: Int
    public var end: Int
    public var head: String
    public var lines: [String]
    public init(file: String, side: String, start: Int, end: Int, head: String, lines: [String]) {
        self.file = file; self.side = side; self.start = start; self.end = end; self.head = head; self.lines = lines
    }
    public var lineLabel: String { (side == "old" ? "removed " : isText ? "text " : "") + (start == end ? "line \(start)" : "lines \(start)–\(end)") }
    /// The side of a comment on a content step's text (#417): `start`–`end` are lines of the
    /// step's Markdown source (its explanation as saved) and `lines` their text; `file` is
    /// empty, and the comment's step says which text it is.
    public static let textSide = "text"
    public var isText: Bool { side == Self.textSide }
    public static func text(start: Int, end: Int, head: String, lines: [String]) -> ReviewAnchor {
        ReviewAnchor(file: "", side: textSide, start: start, end: end, head: head, lines: lines)
    }
}

public struct ReviewComment: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    /// The guide version it was written on.
    public var version: Int
    public var stepID: String?
    /// Nil for a step comment.
    public var anchor: ReviewAnchor?
    /// The step's context excerpt (its index in the step) the reviewer commented
    /// in (#205), so the thread shows there and not in a diff of the same file.
    public var context: Int?
    /// "human" for the reviewer, else the agent session's ID: the lead's own
    /// comments when it reviews someone else's PR (#195).
    public var authorID: String
    public var authorName: String?
    /// An agent comment's kind: question, issue or nit (`ReviewComment.kinds`).
    public var kind: String?
    /// The reviewer took an agent comment as their own (#195), for example to
    /// post it with their review later.
    public var adoptedAt: Date?
    /// The reviewer dismissed an agent comment; it is resolved as well.
    public var dismissedAt: Date?
    /// The reviewer kept their comment to post later, for example on GitHub (#212):
    /// it wasn't sent to the lead. An agent reads it with ymux_review_comments_to_post.
    public var held: Bool?
    /// An agent posted it (a kept or adopted comment) and said so with
    /// ymux_mark_review_comments_posted (#212), with the link it gave, if any.
    public var postedAt: Date?
    public var postedURL: String?
    /// The reviewer's wording for posting an agent comment they adopted (#285); nil posts
    /// the agent's own text. The agent's message stays as it wrote it.
    public var postText: String?
    /// When the reviewer last edited the comment's text to post (#285).
    public var editedAt: Date?
    /// When the reviewer last asked the lead to proofread this comment to post (#452); the lead
    /// answers in its thread and the comment's text stays the reviewer's.
    public var proofreadAt: Date?
    public var body: String
    public var createdAt = Date()
    public var replies: [ReviewReply] = []
    public var resolvedAt: Date?
    public init(version: Int, stepID: String?, anchor: ReviewAnchor?, authorID: String, body: String, createdAt: Date = Date()) {
        self.version = version; self.stepID = stepID; self.anchor = anchor; self.authorID = authorID; self.body = body; self.createdAt = createdAt
    }
    public enum Status: String, Sendable { case open, asked, agent, replied, held, resolved }
    /// A comment on the guide's summary, the change as a whole (#203): neither a step nor lines.
    public var isOnSummary: Bool { stepID == nil && anchor == nil }
    /// Open until the agent replies, replied until the reviewer answers again
    /// (open) or resolves it; asked while the agent's last reply is a question
    /// for the reviewer (round 3). An agent's own comment is `agent` until
    /// someone replies (#195). A comment the reviewer kept to post later is
    /// `held` until it is posted or dropped (resolved) (#212).
    public var status: Status {
        if resolvedAt != nil { return .resolved }
        if held == true { return .held }
        guard let last = replies.last else { return authorID == "human" ? .open : .agent }
        if last.authorID == "human" { return .open }
        return last.asksUser == true ? .asked : .replied
    }
}

extension ReviewComment {
    /// The kinds of comment an agent writes on someone else's PR (#195).
    public static let kinds = ["question", "issue", "nit"]
    public var isAgent: Bool { authorID != "human" }
    /// When the thread last got a reply (or, without one, when it was written).
    public var latestReplyAt: Date { replies.last?.createdAt ?? createdAt }
    /// A thread still under discussion: not resolved, and not one the reviewer kept to post (#212).
    public var isOpenThread: Bool { status != .resolved && status != .held }
    /// Waiting for an agent to post it (#212): the reviewer's comment kept for
    /// later and not dropped, or an agent comment the reviewer adopted.
    public var awaitsPosting: Bool {
        guard postedAt == nil else { return false }
        return isAgent ? adoptedAt != nil && dismissedAt == nil : held == true && resolvedAt == nil
    }
    public var kindLabel: String? { kind.map { $0.prefix(1).uppercased() + $0.dropFirst() } }
    /// The text an agent posts (#285): the reviewer's own comment, or for an adopted agent
    /// comment the reviewer's wording if they changed it.
    public var textToPost: String { isAgent ? postText ?? body : body }
    /// The reviewer can change the text to post while it waits to be posted (#285). Nothing
    /// in it has reached the lead: a kept comment wasn't sent, and an adopted agent comment
    /// keeps the agent's text and changes only `postText`. Posted ones stay as they went out.
    public var canEditForPosting: Bool { awaitsPosting }
    /// The reviewer's own comment kept to post (#286), including one they chose not to post:
    /// it never reached the lead and isn't posted, so deleting it loses nothing anyone saw.
    /// An agent comment is the lead's and stays; Un-adopt takes it off the posting list.
    public var canDelete: Bool { !isAgent && held == true && postedAt == nil }
    /// The lead hasn't answered the reviewer's request to proofread it yet (#452). A request
    /// older than `proofreadWait` no longer counts, so a lead that never answers doesn't block
    /// asking again.
    public func proofreadPending(now: Date = Date()) -> Bool {
        guard awaitsPosting, let asked = proofreadAt, now.timeIntervalSince(asked) < Self.proofreadWait else { return false }
        return !replies.contains { $0.authorID != "human" && $0.createdAt >= asked }
    }
    public static let proofreadWait: TimeInterval = 30 * 60
    /// The reviewer can answer in the thread of a comment kept to post once the lead has
    /// replied there, such as with suggestions they asked for (#452); the comment stays kept.
    public var canReplyWhileKept: Bool { status == .held && replies.contains { $0.authorID != "human" } }
}

/// The pull request a guide reviews (#195): its link, and the remote of the
/// checkout that has it, so Fetch can read `pull/N/head`.
public struct ReviewPullRequest: Codable, Equatable, Sendable {
    public var url: String
    public var number: Int
    public var remote: String?
    public init(url: String, number: Int, remote: String? = nil) { self.url = url; self.number = number; self.remote = remote }
    /// A GitHub (or GitHub Enterprise) pull request link, normalized; nil for anything else.
    public static func parse(_ text: String) -> ReviewPullRequest? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme?.lowercased() == "https",
              let pull = PullRequest(url) else { return nil }
        let r = pull.repository
        return ReviewPullRequest(url: "https://\(r.host)/\(r.owner)/\(r.name)/pull/\(pull.number)", number: pull.number)
    }
    var repository: GitRepository? { URL(string: url).flatMap(PullRequest.init)?.repository }
    /// `repo#12`, as the Review page's step list shows it (#236).
    public var label: String { (repository?.name ?? "") + "#\(number)" }
}

public struct ReviewReply: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID().uuidString
    public var authorID: String
    public var authorName: String?
    public var body: String
    /// A commit the reply points to, such as the fix it describes.
    public var commit: String?
    /// The agent asks the reviewer something and waits for the answer in the thread.
    public var asksUser: Bool?
    public var createdAt = Date()
    public init(authorID: String, authorName: String? = nil, body: String, commit: String? = nil, asksUser: Bool? = nil, createdAt: Date = Date()) {
        self.authorID = authorID; self.authorName = authorName; self.body = body; self.commit = commit; self.asksUser = asksUser; self.createdAt = createdAt
    }
}

// MARK: - Saving a guide: the agent's steps checked against the diff

/// A step as the agent sends it to `ymux_save_review_guide`.
public struct ReviewStepInput: Equatable, Sendable {
    public var title: String?
    public var explanation: String?
    public var units: [String]
    public var context: [(file: String, start: Int, end: Int)]
    public var previousStep: Int?
    public var prDescription = false
    public var revisionNote: String?
    /// References to show collapsed ("U7", "file:path", or "*" for the whole step), each with an optional reason; nil keeps a continued step's.
    public var collapse: [(ref: String, reason: String?)]?
    public init(title: String?, explanation: String?, units: [String], context: [(file: String, start: Int, end: Int)] = [], previousStep: Int? = nil, revisionNote: String? = nil,
                collapse: [(ref: String, reason: String?)]? = nil) {
        self.title = title; self.explanation = explanation; self.units = units; self.context = context; self.previousStep = previousStep; self.revisionNote = revisionNote; self.collapse = collapse
    }
    public static func == (a: Self, b: Self) -> Bool {
        a.title == b.title && a.explanation == b.explanation && a.units == b.units && a.previousStep == b.previousStep && a.prDescription == b.prDescription && a.revisionNote == b.revisionNote &&
            a.context.map { "\($0.file):\($0.start)-\($0.end)" } == b.context.map { "\($0.file):\($0.start)-\($0.end)" } &&
            a.collapse?.map { $0.ref + "|" + ($0.reason ?? "") } == b.collapse?.map { $0.ref + "|" + ($0.reason ?? "") }
    }

    /// Reads the tool's `steps` array.
    public static func parse(_ value: Any?) throws -> [ReviewStepInput] {
        guard let items = value as? [Object] else { throw YmuxError.message("steps must be an array of step objects") }
        return try items.enumerated().map { index, item in
            let units: [String]
            if let list = item["units"] { guard let strings = list as? [String] else { throw YmuxError.message("Step \(index + 1): units must be an array of strings such as \"U3\", \"U4:2-5\" or \"file:path\"") }; units = strings } else { units = [] }
            var context: [(String, Int, Int)] = []
            if let list = item["context"] {
                guard let entries = list as? [Object] else { throw YmuxError.message("Step \(index + 1): context must be an array of {file, start, end}") }
                for entry in entries {
                    guard let file = entry["file"] as? String, let start = entry["start"] as? Int, let end = entry["end"] as? Int else { throw YmuxError.message("Step \(index + 1): each context entry needs file, start and end") }
                    context.append((file, start, end))
                }
            }
            if let previous = item["previous_step"], !(previous is Int) { throw YmuxError.message("Step \(index + 1): previous_step must be a step number") }
            var collapse: [(ref: String, reason: String?)]?
            if let list = item["collapse"] {
                guard let entries = list as? [Object] else { throw YmuxError.message("Step \(index + 1): collapse must be an array of {ref, reason}") }
                collapse = try entries.map { entry in
                    guard let ref = entry["ref"] as? String else { throw YmuxError.message("Step \(index + 1): each collapse entry needs ref: \"U7\", \"file:path\" or \"*\" for the whole step") }
                    if let reason = entry["reason"], !(reason is String) { throw YmuxError.message("Step \(index + 1): a collapse reason must be text") }
                    return (ref, (entry["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty)
                }
            }
            if let marker = item["pr_description"], !(marker is Bool) { throw YmuxError.message("Step \(index + 1): pr_description must be true or false") }
            var input = ReviewStepInput(title: item["title"] as? String, explanation: item["explanation"] as? String, units: units, context: context,
                                        previousStep: item["previous_step"] as? Int, revisionNote: item["revision_note"] as? String, collapse: collapse)
            input.prDescription = item["pr_description"] as? Bool == true
            return input
        }
    }
}

public enum ReviewGuides {
    public static let titleLimit = 200
    public static let explanationLimit = 20000
    public static let summaryLimit = 8000
    public static let commentLimit = 32000
    public static let contextLineLimit = 200
    public static let collapseReasonLimit = 200

    public struct Saved: Sendable {
        public var steps: [ReviewStep]
        public var warnings: [String]
    }

    /// Checks the agent's steps against `diff` and resolves their unit references.
    /// Hard errors (unknown units, lines assigned twice, changed lines left out)
    /// throw; soft warnings come back with the steps. `previous` is the version a
    /// revision continues; `headLines` reads a file at the head, for context.
    public static func resolve(_ inputs: [ReviewStepInput], diff: ReviewDiff, previous: ReviewGuideVersion?, summary: String, leastCertain: String, notVerified: String,
                               head: String = "", headLines: (String) -> [String]?, otherErrors: [String] = [], prDescriptions: [Int: String] = [:]) throws -> Saved {
        var errors: [String] = []
        guard !diff.isEmpty else { throw YmuxError.message("There are no committed changes between base and head; commit the work first, then call ymux_review_diff again.") }
        guard !inputs.isEmpty else { throw YmuxError.message("A guide needs at least one step") }
        if summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { errors.append("summary is empty: say what the change makes possible or fixes, and the approach") }
        for (name, text) in [("summary", summary), ("least_certain", leastCertain), ("not_verified", notVerified)] where text.count > summaryLimit {
            errors.append("\(name) is longer than \(summaryLimit) characters")
        }
        // Coverage of each unit: unit number → the step (index) of each of its lines (index 0 = whole-unit, for whole-file units).
        var owners: [Int: [Int?]] = [:]
        for unit in diff.units { owners[unit.number] = Array(repeating: nil, count: unit.isWhole ? 1 : max(unit.lineCount, 1)) }
        var duplicates: [String] = []
        var steps: [ReviewStep] = []
        let carriedKeys = previous.map { carried($0, to: diff, head: head, lines: headLines) } ?? [:]
        var usedPrevious: Set<Int> = []
        func claim(_ unit: ReviewUnit, _ range: ClosedRange<Int>?, step: Int) {
            let indices = unit.isWhole ? [0] : (range.map { Array(($0.lowerBound - 1)...($0.upperBound - 1)) } ?? Array(0..<max(unit.lineCount, 1)))
            var clashes: [Int: [Int]] = [:]
            for i in indices {
                if let other = owners[unit.number]![i], other != step { clashes[other, default: []].append(i + 1) }
                else { owners[unit.number]![i] = step }
            }
            for (other, lines) in clashes.sorted(by: { $0.key < $1.key }) {
                duplicates.append("\(unit.label)\(unit.isWhole ? "" : " " + Self.lineList(lines)) in both step \(other + 1) and step \(step + 1)")
            }
        }
        for (index, input) in inputs.enumerated() {
            let label = "Step \(index + 1)"
            var base: ReviewStep?
            if let number = input.previousStep {
                if let previous {
                    if number < 1 || number > previous.steps.count { errors.append("\(label): previous_step \(number) is not a step of version \(previous.number), which has \(previous.steps.count)") }
                    else if !usedPrevious.insert(number).inserted { errors.append("\(label): previous_step \(number) is continued by more than one step") }
                    else { base = previous.steps[number - 1] }
                } else { errors.append("\(label): previous_step only applies with revises") }
            }
            let prDescription = prDescriptions[index]
            let title = prDescription == nil ? (input.title ?? base?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ReviewPullRequestDescription.title
            let explanation = prDescription ?? (input.explanation ?? base?.explanation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty || title.count > titleLimit { errors.append("\(label): title must be 1–\(titleLimit) characters") }
            if prDescription == nil, explanation.isEmpty || explanation.count > explanationLimit { errors.append("\(label): explanation must be 1–\(explanationLimit) characters of Markdown") }
            if prDescription != nil, !input.units.isEmpty || !input.context.isEmpty || base?.isContent == false {
                errors.append("\(label): a pr_description step cannot have units or context or continue a code step")
            }
            var refs: [ReviewRef] = []
            // A continued step keeps the lines of its units that are unchanged in this
            // diff and matched without doubt (see `carried`).
            for ref in base?.refs ?? [] {
                guard let key = carriedKeys[ref.unit], let unit = diff.unit(key: key) else { continue }
                refs.append(ReviewRef(unit: key, start: ref.start, end: ref.end))
                claim(unit, ref.start.map { $0...(ref.end ?? $0) }, step: index)
            }
            for text in input.units {
                switch Self.reference(text, diff: diff) {
                case .failure(let failure): errors.append("\(label): " + failure.message)
                case .success(let resolved):
                    for (unit, range) in resolved {
                        refs.append(ReviewRef(unit: unit.key, start: range?.lowerBound, end: range?.upperBound))
                        claim(unit, range, step: index)
                    }
                }
            }
            var context: [ReviewContext] = []
            for entry in input.context {
                guard entry.start >= 1, entry.end >= entry.start, entry.end - entry.start < contextLineLimit else {
                    errors.append("\(label): context \(entry.file):\(entry.start)-\(entry.end) must be 1–\(contextLineLimit) lines with start ≤ end"); continue
                }
                guard let lines = headLines(entry.file) else { errors.append("\(label): context file \(entry.file) isn't a text file at head"); continue }
                guard entry.end <= lines.count else { errors.append("\(label): context \(entry.file):\(entry.start)-\(entry.end) is past the file's \(lines.count) lines"); continue }
                context.append(ReviewContext(file: entry.file, start: entry.start, end: entry.end, lines: Array(lines[(entry.start - 1)..<entry.end])))
            }
            // A continued step keeps its context unless it sends new context, also when it adds units (#438).
            if input.context.isEmpty, let base { context = base.context }
            // A step without code is a content step (#417): its explanation alone, such as a video or
            // the PR's description. A continued step whose code is all gone is still a mistake.
            let lostCode = base.map { !$0.isContent } ?? false
            if refs.isEmpty && context.isEmpty && lostCode && !errors.contains(where: { $0.hasPrefix(label + ":") }) {
                errors.append("\(label): none of the units of the step it continues (previous_step \(input.previousStep ?? 0)) are in this diff; reference this step's units, or for a step of text and media only, omit previous_step")
            }
            var step = ReviewStep(title: title, explanation: explanation, revisionNote: input.revisionNote?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty, refs: Self.merged(refs), context: context)
            if let base { step.id = base.id }
            if prDescription != nil { step.isPullRequestDescription = true }
            // What to show collapsed: whole units or files of this step, or all of it.
            if let collapse = input.collapse {
                let own = Set(step.refs.map(\.unit))
                var resolved: [ReviewCollapse] = []
                for (ref, reason) in collapse {
                    if (reason?.count ?? 0) > collapseReasonLimit { errors.append("\(label): a collapse reason is limited to \(collapseReasonLimit) characters"); continue }
                    if ref.trimmingCharacters(in: .whitespaces) == "*" { resolved.append(ReviewCollapse(units: [], all: true, reason: reason)); continue }
                    switch Self.reference(ref, diff: diff) {
                    case .failure(let failure): errors.append("\(label): collapse " + failure.message)
                    case .success(let units):
                        if units.contains(where: { $0.1 != nil }) { errors.append("\(label): collapse \(ref): collapse whole units or files, not line ranges"); continue }
                        let outside = units.map(\.0).filter { !own.contains($0.key) }
                        if !outside.isEmpty { errors.append("\(label): collapse \(ref): " + outside.map(\.label).joined(separator: ", ") + " isn't in this step's units"); continue }
                        resolved.append(ReviewCollapse(units: units.map(\.0.key), reason: reason))
                    }
                }
                step.collapsed = resolved.isEmpty ? nil : resolved
            } else if let kept = base?.collapsed {
                // A continued step keeps its collapsed units that carried over.
                let carried = kept.compactMap { item -> ReviewCollapse? in
                    if item.all == true { return item }
                    let units = item.units.compactMap { carriedKeys[$0] }
                    return units.isEmpty ? nil : ReviewCollapse(units: units, reason: item.reason)
                }
                step.collapsed = carried.isEmpty ? nil : carried
            }
            if (step.revisionNote?.count ?? 0) > titleLimit * 10 { errors.append("\(label): revision_note is limited to \(titleLimit * 10) characters") }
            steps.append(step)
        }
        // Collapsing hides a unit everywhere, so a step collapses only units it holds whole (R4-8).
        for (index, step) in steps.enumerated() {
            guard let collapsed = step.collapsed else { continue }
            func whole(_ key: String) -> Bool { diff.unit(key: key).map { unit in owners[unit.number]?.allSatisfy { $0 == index } ?? false } ?? false }
            if inputs[index].collapse != nil {
                for key in Set(collapsed.flatMap(\.units)) where !whole(key) {
                    let label = diff.unit(key: key)?.label ?? key
                    errors.append("Step \(index + 1): collapse \(label): other steps hold some of its lines; collapse only units this step holds whole")
                }
            } else {
                let kept = collapsed.compactMap { item -> ReviewCollapse? in
                    if item.all == true { return item }
                    let units = item.units.filter(whole)
                    return units.isEmpty ? nil : ReviewCollapse(units: units, reason: item.reason)
                }
                steps[index].collapsed = kept.isEmpty ? nil : kept
            }
        }
        errors += duplicates.prefix(30).map { "Assigned twice: " + $0 }
        var missing: [String] = []
        for unit in diff.units {
            let lines = owners[unit.number]!.enumerated().filter { $0.element == nil }.map { $0.offset + 1 }
            guard !lines.isEmpty else { continue }
            missing.append(unit.isWhole || lines.count == owners[unit.number]!.count ? unit.label + (unit.isWhole ? " (whole file \(diff.files[unit.file].path))" : " (all \(unit.lineCount) lines)") : unit.label + " " + Self.lineList(lines))
        }
        if !missing.isEmpty {
            errors.append("Changed lines in no step: " + missing.prefix(40).joined(separator: ", ") + (missing.count > 40 ? ", and \(missing.count - 40) more units" : "") + ". Every changed line must belong to exactly one step.")
        }
        errors += otherErrors
        guard errors.isEmpty else {
            throw YmuxError.message("The guide wasn't saved:\n- " + errors.prefix(60).joined(separator: "\n- ") + "\nFix these and call ymux_save_review_guide again; nothing else changed.")
        }
        return Saved(steps: steps, warnings: warnings(steps, diff: diff, leastCertain: leastCertain, notVerified: notVerified))
    }

    /// "U3", "U4:2-5", "U4:7" or "file:path".
    static func reference(_ text: String, diff: ReviewDiff) -> Result<[(ReviewUnit, ClosedRange<Int>?)], ReviewReferenceError> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("file:") {
            let path = String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard let file = diff.files.firstIndex(where: { $0.path == path || $0.oldPath == path && $0.status == .deleted }) else {
                return .failure(.init(message: "\(text) doesn't name a changed file; use the path ymux_review_diff shows"))
            }
            return .success(diff.files[file].units.compactMap { diff.unit($0) }.map { ($0, nil) })
        }
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        guard let head = parts.first, head.count > 1, head.first == "U" || head.first == "u", let number = Int(head.dropFirst()) else {
            return .failure(.init(message: "\"\(text)\" isn't a unit reference; use U<n>, U<n>:<first>-<last> or file:<path>"))
        }
        guard let unit = diff.unit(number) else { return .failure(.init(message: "unknown unit \(text) (this diff has U1–U\(diff.units.count))")) }
        guard parts.count == 2 else { return .success([(unit, nil)]) }
        if unit.isWhole { return .failure(.init(message: "\(unit.label) is a whole-file unit (\(unit.wholeReason ?? "whole file")); reference it as \(unit.label)")) }
        let bounds = parts[1].split(separator: "-", maxSplits: 1).map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard (1...2).contains(bounds.count), let first = bounds[0], let last = bounds.count == 2 ? bounds[1] : first, first >= 1, last >= first else {
            return .failure(.init(message: "\"\(text)\": write a line range as U<n>:<first>-<last>"))
        }
        guard last <= unit.lineCount else { return .failure(.init(message: "\(text) is outside \(unit.label)'s \(unit.lineCount) lines")) }
        return .success([(unit, first...last)])
    }
    struct ReviewReferenceError: Error { var message: String }

    /// Joins a step's references to the same unit, and a unit covered completely becomes a whole reference.
    static func merged(_ refs: [ReviewRef]) -> [ReviewRef] {
        var order: [String] = [], whole: Set<String> = [], ranges: [String: [ClosedRange<Int>]] = [:]
        for ref in refs {
            if !order.contains(ref.unit) { order.append(ref.unit) }
            if let start = ref.start { ranges[ref.unit, default: []].append(start...(ref.end ?? start)) } else { whole.insert(ref.unit) }
        }
        return order.flatMap { key -> [ReviewRef] in
            if whole.contains(key) { return [ReviewRef(unit: key)] }
            var result: [ClosedRange<Int>] = []
            for range in (ranges[key] ?? []).sorted(by: { $0.lowerBound < $1.lowerBound }) {
                if let last = result.last, range.lowerBound <= last.upperBound + 1 { result[result.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound) }
                else { result.append(range) }
            }
            return result.map { ReviewRef(unit: key, start: $0.lowerBound, end: $0.upperBound) }
        }
    }

    static func lineList(_ lines: [Int]) -> String {
        var parts: [String] = [], start = lines.first ?? 0, previous = start
        for line in lines.dropFirst() + [Int.min] {
            if line == previous + 1 { previous = line; continue }
            parts.append(start == previous ? "line \(start)" : "lines \(start)–\(previous)")
            start = line; previous = line
        }
        return parts.joined(separator: ", ")
    }

    // MARK: Soft warnings

    static func isTestPath(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return path.lowercased().range(of: #"(^|/)(tests?|__tests__|specs?|testing)/"#, options: .regularExpression) != nil
            || name.range(of: #"(Tests?\.[A-Za-z]+$|[_.-](test|tests|spec)\.[A-Za-z]+$|^test_)"#, options: .regularExpression) != nil
    }

    /// The changed lines each step holds, by file path.
    static func stepLines(_ step: ReviewStep, diff: ReviewDiff, carried: [String: String]? = nil) -> [String: Int] {
        var lines: [String: Int] = [:]
        for ref in step.refs {
            guard let key = carried.map({ $0[ref.unit] }) ?? ref.unit, let unit = diff.unit(key: key) else { continue }
            let count = ref.start.map { (ref.end ?? $0) - $0 + 1 } ?? unit.lineCount
            lines[diff.files[unit.file].path, default: 0] += count
        }
        return lines
    }

    public static func warnings(_ steps: [ReviewStep], diff: ReviewDiff, leastCertain: String, notVerified: String) -> [String] {
        var warnings: [String] = []
        let perStep = steps.map { stepLines($0, diff: diff) }
        // Content steps (#417) hold no files, so they don't count here.
        let filesPerStep = steps.indices.filter { !steps[$0].isContent }.map { Set(perStep[$0].keys) }
        var stepsPerFile: [String: Int] = [:]
        for files in filesPerStep { for file in files { stepsPerFile[file, default: 0] += 1 } }
        if filesPerStep.count >= 2, filesPerStep.allSatisfy({ $0.count == 1 }), stepsPerFile.values.allSatisfy({ $0 == 1 }) {
            warnings.append("Each step covers exactly one file, and each file is in exactly one step: this reads as a list of files. Group lines by intent instead, splitting files across steps where needed (see the writing guide), or say in the summary why one intent per file is right here.")
        }
        let paths = diff.files.flatMap { [$0.path, $0.oldPath].compactMap { $0 } }
        let names = Set(paths.flatMap { path -> [String] in
            let name = (path as NSString).lastPathComponent.lowercased()
            return [path.lowercased(), name, (name as NSString).deletingPathExtension]
        })
        for (i, step) in steps.enumerated() {
            let title = step.title.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "`'\" .:"))
            let words = title.split(whereSeparator: { $0.isWhitespace })
            let fileWords = words.filter { word in let w = word.trimmingCharacters(in: CharacterSet(charactersIn: "`'\",:()")); return names.contains(w) && (w.contains(".") || w.contains("/") || words.count == 1) }
            if names.contains(title) || (!fileWords.isEmpty && words.count <= fileWords.count + 2 && words.count <= 4) {
                warnings.append("Step \(i + 1)'s title (\"\(step.title)\") is a file name. Use a title that says what the step does, such as \"Save the draft before Esc clears it\".")
            }
        }
        // No step-size or step-count warnings: lock files and large refactors can't
        // meet a number, and the writing guide asks for judgment instead (#188 round 2).
        let testLines = perStep.map { $0.filter { Self.isTestPath($0.key) }.values.reduce(0, +) }
        let allTests = testLines.reduce(0, +)
        if steps.count >= 3, allTests > 0, testLines.last == allTests {
            warnings.append("All test changes are in the last step. Put each test in the step whose behavior it verifies.")
        }
        if leastCertain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            warnings.append("least_certain is empty. Say which part you are least sure of, so the reviewer looks there first.")
        }
        if notVerified.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            warnings.append("not_verified is empty. Say what you didn't test or check (write \"Nothing\" only if that is true).")
        }
        return warnings
    }

    // MARK: Carry-over between versions

    /// How a version's steps map onto `diff`: for each unit of `diff`, the steps
    /// holding its lines (by the version's unit keys). Units with no step are new
    /// or changed since the version was written.
    public struct Assignment: Sendable {
        /// Unit number → (step index, line range or nil for the whole unit).
        public var owners: [Int: [(step: Int, range: ClosedRange<Int>?)]] = [:]
        /// Units of `diff` in no step.
        public var unassigned: [Int] = []
        /// Per step: references to units that are no longer in `diff`, or can't be matched without doubt.
        public var lost: [Int] = []
        /// The version's unit keys that carry over to `diff`, and the key each has there.
        public var carried: [String: String] = [:]
        public func step(of unit: Int, line: Int?) -> Int? { steps(of: unit, line: line).first }
        /// Every step holding a unit's line (`line` numbered as in the unit), in the order saved.
        public func steps(of unit: Int, line: Int?) -> [Int] {
            (owners[unit] ?? []).filter { entry in entry.range.map { range in line.map(range.contains) ?? false } ?? true }.map(\.step)
        }
    }

    public static func assign(_ version: ReviewGuideVersion, to diff: ReviewDiff, head: String = "", lines: (String) -> [String]? = { _ in nil }) -> Assignment {
        var assignment = Assignment()
        var byKey: [String: Int] = [:]
        for unit in diff.units { byKey[unit.key] = unit.number }
        assignment.carried = carried(version, to: diff, head: head, lines: lines)
        assignment.lost = Array(repeating: 0, count: version.steps.count)
        for (s, step) in version.steps.enumerated() {
            for ref in step.refs {
                guard let key = assignment.carried[ref.unit], let number = byKey[key] else { assignment.lost[s] += 1; continue }
                assignment.owners[number, default: []].append((s, ref.start.map { $0...(ref.end ?? $0) }))
            }
        }
        assignment.unassigned = diff.units.map(\.number).filter { assignment.owners[$0] == nil }
        return assignment
    }

    /// How the version's unit keys map onto `diff` (old key → new key). A key is a
    /// path, a content hash and, for the n-th identical change in a file, "#n".
    /// At the version's own head the diff is the same, so every key maps to
    /// itself. After the code changed, a change that occurs once in the file on
    /// both sides keeps its key. A repeated identical change (#188 review F7) is
    /// matched by the three lines above and below each occurrence, as saved with
    /// the version (`unitContexts`): an occurrence maps only when exactly one
    /// occurrence on each side has those surroundings. Anything else is new to
    /// the guide: unassigned, and the steps that held it lose their viewed marks.
    public static func carried(_ version: ReviewGuideVersion, to diff: ReviewDiff, head: String = "", lines: (String) -> [String]? = { _ in nil }) -> [String: String] {
        let oldKeys = version.savedUnitKeys
        let newKeys = diff.units.map(\.key)
        if !head.isEmpty, head == version.head { return Dictionary(Set(oldKeys).intersection(newKeys).map { ($0, $0) }, uniquingKeysWith: { a, _ in a }) }
        var oldBy: [String: [String]] = [:], newBy: [String: [String]] = [:]
        for key in oldKeys { oldBy[baseKey(key), default: []].append(key) }
        for key in newKeys { newBy[baseKey(key), default: []].append(key) }
        var result: [String: String] = [:]
        for (base, olds) in oldBy {
            guard let news = newBy[base] else { continue }
            if olds.count == 1, news.count == 1 { result[olds[0]] = news[0]; continue }
            guard let saved = version.unitContexts else { continue }
            let oldContexts = olds.map { saved[$0] }
            let newContexts = news.map { key in diff.unit(key: key).flatMap { occurrenceContext($0, in: diff, lines: lines) } }
            for (i, old) in olds.enumerated() {
                guard let context = oldContexts[i], oldContexts.filter({ $0 == context }).count == 1 else { continue }
                let matches = news.indices.filter { newContexts[$0] == context }
                if matches.count == 1 { result[old] = news[matches[0]] }
            }
        }
        return result
    }
    /// A hash of the three lines above and below a line unit, on the new side, or
    /// nil for a whole-file unit or when the file's content isn't available.
    static func occurrenceContext(_ unit: ReviewUnit, in diff: ReviewDiff, lines: (String) -> [String]?) -> String? {
        guard let h = unit.hunk else { return nil }
        let file = diff.files[unit.file], hunk = file.hunks[h]
        guard let content = lines(file.path) else { return nil }
        let first = hunk.newCount > 0 ? hunk.newStart : hunk.newStart + 1
        let end = hunk.newCount > 0 ? hunk.newStart + hunk.newCount : hunk.newStart + 1
        let lower = min(content.count, max(0, first - 4)), upper = min(content.count, max(lower, first - 1))
        let after = min(content.count, max(0, end - 1))
        let above = content[lower..<upper], below = content[after..<min(content.count, after + 3)]
        return ReviewDiff.hash((Array(above) + ["\u{1}"] + Array(below)).joined(separator: "\n"))
    }
    /// Files of `diff` with a change that repeats (in `diff` or in `version`), whose
    /// content `carried` needs.
    public static func repeatedChangePaths(_ version: ReviewGuideVersion?, _ diff: ReviewDiff) -> Set<String> {
        var count: [String: Int] = [:]
        for key in diff.units.map(\.key) { count[baseKey(key), default: 0] += 1 }
        var old: [String: Int] = [:]
        for key in version?.unitKeys ?? [] { old[baseKey(key), default: 0] += 1 }
        return Set(diff.units.filter { (count[baseKey($0.key)] ?? 0) > 1 || (old[baseKey($0.key)] ?? 0) > 1 }.map { diff.files[$0.file].path })
    }
    /// The surroundings of every line unit of `diff`, saved with a version.
    public static func occurrenceContexts(_ diff: ReviewDiff, lines: (String) -> [String]?) -> [String: String] {
        Dictionary(diff.units.compactMap { unit in occurrenceContext(unit, in: diff, lines: lines).map { (unit.key, $0) } }, uniquingKeysWith: { a, _ in a })
    }
    /// A unit key without its "#n" occurrence suffix.
    static func baseKey(_ key: String) -> String {
        guard let hash = key.lastIndex(of: "#"), key[key.index(after: hash)...].allSatisfy(\.isNumber), key.index(after: hash) < key.endIndex else { return key }
        return String(key[..<hash])
    }

    /// What viewed marks compare: the code a step shows now, its changed lines
    /// (by unit key, which is the content) and its context. Its title,
    /// explanation and revision note don't count (#194): a new version that
    /// rewords a step whose code didn't change keeps the step viewed.
    /// A content step (#417) has no code: its explanation is what the reviewer viewed.
    public static func fingerprint(_ step: ReviewStep, diff: ReviewDiff, carried: [String: String]? = nil) -> String {
        if step.isContent { return ReviewDiff.hash(["content", step.explanation].joined(separator: "\u{1}")) }
        return ReviewDiff.hash(["code", codeText(step, diff: diff, carried: carried)].joined(separator: "\u{1}"))
    }
    /// The fingerprint of marks made before #194, which also covered the title
    /// and explanation; a mark equal to it still counts as viewed.
    public static func legacyFingerprint(_ step: ReviewStep, diff: ReviewDiff, carried: [String: String]? = nil) -> String {
        ReviewDiff.hash([step.title, step.explanation, codeText(step, diff: diff, carried: carried)].joined(separator: "\u{1}"))
    }
    private static func codeText(_ step: ReviewStep, diff: ReviewDiff, carried: [String: String]?) -> String {
        // The saved keys, so a mark made at the version's own head still matches after a carry-over.
        let present = step.refs.filter { ref in carried.map { $0[ref.unit] != nil } ?? (diff.unit(key: ref.unit) != nil) }.map { "\($0.unit):\($0.start ?? 0)-\($0.end ?? 0)" }
        let context = step.context.map { "\($0.file):\($0.lines.joined(separator: "\n"))" }
        return [present.joined(separator: ","), context.joined(separator: "\u{2}")].joined(separator: "\u{1}")
    }
    /// Whether `mark`, a step's viewed mark, matches its content now.
    public static func isViewed(_ mark: String?, _ step: ReviewStep, diff: ReviewDiff, carried: [String: String]? = nil) -> Bool {
        guard let mark else { return false }
        return mark == fingerprint(step, diff: diff, carried: carried) || mark == legacyFingerprint(step, diff: diff, carried: carried)
    }

    /// Viewed marks for a new version's steps that start without one (#194): a
    /// step whose code is the same as a step the reviewer marked viewed in the
    /// previous version gets that mark, even when the version was rewritten
    /// (new step IDs) rather than revised. Marks are made at a version's own
    /// head, so both fingerprints are taken there. Step IDs that already have a
    /// mark keep it: a continued step's mark is compared by content anyway.
    public static func carriedMarks(_ viewed: [String: String], previous: ReviewGuideVersion?, new version: ReviewGuideVersion, diff: ReviewDiff) -> [String: String] {
        guard let previous else { return [:] }
        func own(_ step: ReviewStep) -> [String: String] { Dictionary(step.refs.map { ($0.unit, $0.unit) }, uniquingKeysWith: { a, _ in a }) }
        var seen: [String: String] = [:]
        for step in previous.steps where isViewed(viewed[step.id], step, diff: diff, carried: own(step)) {
            seen[fingerprint(step, diff: diff, carried: own(step))] = step.id
        }
        var marks: [String: String] = [:]
        for step in version.steps where viewed[step.id] == nil {
            let print = fingerprint(step, diff: diff, carried: own(step))
            if seen[print] != nil { marks[step.id] = print }
        }
        return marks
    }
    public static func summaryFingerprint(_ version: ReviewGuideVersion) -> String {
        // A diagram counts only when present, so marks on versions without one stay valid.
        let diagram = version.diagram.map { [$0.fingerprintText] } ?? []
        return ReviewDiff.hash(([version.summary, version.leastCertain, version.notVerified] + diagram).joined(separator: "\u{1}"))
    }

    // MARK: Comment anchors after changes

    /// Where `anchor`'s lines are now. New-side anchors are looked up in the file
    /// at the current head (following a rename in `diff`), old-side ones among the
    /// removed lines of `diff`. Returns nil (outdated) when the text isn't found;
    /// the nearest match to the original lines wins.
    public static func reanchor(_ anchor: ReviewAnchor, diff: ReviewDiff, headLines: (String) -> [String]?) -> ClosedRange<Int>? {
        let count = anchor.lines.count
        guard count > 0 else { return nil }
        func nearest(_ candidates: [Int]) -> ClosedRange<Int>? {
            candidates.min { abs($0 - anchor.start) < abs($1 - anchor.start) }.map { $0...($0 + count - 1) }
        }
        if anchor.side == "old" {
            guard let file = diff.files.first(where: { ($0.oldPath ?? $0.path) == anchor.file || $0.path == anchor.file }) else { return nil }
            // Removed lines by old line number.
            var removed: [Int: String] = [:]
            for hunk in file.hunks { for (k, text) in hunk.removed.enumerated() { removed[hunk.oldStart + k] = text } }
            let starts = removed.keys.filter { start in (0..<count).allSatisfy { removed[start + $0] == anchor.lines[$0] } }
            return nearest(starts)
        }
        let path = diff.files.first { $0.oldPath == anchor.file && $0.status == .renamed }?.path ?? anchor.file
        guard let lines = headLines(path) else { return nil }
        if anchor.end <= lines.count, anchor.start >= 1, Array(lines[(anchor.start - 1)..<anchor.end]) == anchor.lines { return anchor.start...anchor.end }
        guard lines.count >= count else { return nil }
        let starts = (1...(lines.count - count + 1)).filter { start in lines[start - 1] == anchor.lines[0] && Array(lines[(start - 1)..<(start - 1 + count)]) == anchor.lines }
        return nearest(starts)
    }
    /// Where a text anchor's lines (#417) are in `step`'s Markdown source: its own lines while
    /// they're unchanged, else the nearest place with the same text; nil (outdated) when the
    /// step is gone or no longer has them.
    public static func reanchorText(_ anchor: ReviewAnchor, in step: ReviewStep?) -> ClosedRange<Int>? {
        guard anchor.isText, let step, step.isContent else { return nil }
        let lines = step.explanationLines
        return reanchor(ReviewAnchor(file: "text", side: "new", start: anchor.start, end: anchor.end, head: anchor.head, lines: anchor.lines),
                        diff: ReviewDiff(), headLines: { _ in lines })
    }
    /// The file a new-side anchor's lines are in now, following a rename.
    public static func anchorPath(_ anchor: ReviewAnchor, diff: ReviewDiff) -> String {
        anchor.side == "old" ? anchor.file : diff.files.first { $0.oldPath == anchor.file && $0.status == .renamed }?.path ?? anchor.file
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

enum ReviewOrderConflict: LocalizedError {
    case membership, order

    var errorDescription: String? {
        switch self {
        case .membership: "The set of reviews changed. Check the current list and try again."
        case .order: "The review order changed. Check the current order and try again."
        }
    }
}

extension Goal {
    /// Computes a move against the goal the reviewer saw when the drag began.
    /// A sidebar move permutes only the listed slots, keeping hidden and done guides in place.
    public func reviewOrder(moving source: String, relativeTo target: String, after: Bool, listedOnly: Bool) -> [String]? {
        let all = orderedReviewGuides
        let movable = listedOnly ? all.filter(\.isListed) : all
        var ids = movable.map(\.id)
        guard source != target, let start = ids.firstIndex(of: source) else { return nil }
        ids.remove(at: start)
        guard let end = ids.firstIndex(of: target) else { return nil }
        ids.insert(source, at: after ? end + 1 : end)
        guard ids != movable.map(\.id) else { return nil }
        var reordered = ids.makeIterator()
        return all.map { listedOnly && !$0.isListed ? $0.id : reordered.next() ?? $0.id }
    }

    /// All reviews in presentation order, including hidden and done ones. Older goals
    /// use storage order. New guides append there, after those already ranked.
    public var orderedReviewGuides: [ReviewGuide] {
        let guides = reviewGuides ?? []
        guard let order = reviewGuideOrder, !order.isEmpty, guides.count > 1 else { return guides }
        var unranked = Dictionary(guides.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return order.compactMap { unranked.removeValue(forKey: $0) } + guides.filter { unranked[$0.id] != nil }
    }

    /// The guides listed under the goal in the sidebar (#309; on its Review tab before, #248):
    /// all but the ones the reviewer marked done or hid (#323).
    public var listedReviewGuides: [ReviewGuide] { orderedReviewGuides.filter(\.isListed) }
    /// The guide a Mac before #309 shows on its Review tab: the one the reviewer chose there,
    /// else the first listed. Kept for those clients (`shownReviewGuideID` in the host API).
    public var shownReviewGuide: ReviewGuide? {
        let listed = listedReviewGuides
        return listed.first { $0.id == shownReviewGuideID } ?? listed.first
    }

    /// When this review's oldest unseen agent reply or version arrived (#309), nil when there's
    /// none. A host before #309 marks only the goal (`unseenReplyAt`, set by a reply): while no
    /// guide has a mark of its own, a guide with an agent reply since that time counts.
    public func reviewUnseenAt(_ guide: ReviewGuide) -> Date? {
        if let at = guide.unseenAt { return at }
        guard let since = unseenReplyAt, !(reviewGuides ?? []).contains(where: { $0.unseenAt != nil }) else { return nil }
        return guide.comments.contains { $0.replies.contains { $0.authorID != "human" && $0.createdAt >= since } } ? since : nil
    }
    /// Puts a mark from before #309, the goal's only, on the guides it stands for, so that
    /// marking one guide seen or unseen leaves the others as they were.
    mutating func adoptGoalReviewUnseen() {
        guard unseenReplyAt != nil, let guides = reviewGuides, !guides.contains(where: { $0.unseenAt != nil }) else { return }
        // Read every guide's before setting any: once one has a mark, the goal's no longer counts.
        let marks = guides.map(reviewUnseenAt)
        for (i, mark) in marks.enumerated() where mark != nil { reviewGuides![i].unseenAt = mark }
    }
    /// The goal's mark is the earliest unread mark among its listed guides (#309).
    /// Hidden and done guides keep theirs on the review in the Reviews tab (#323, #370).
    mutating func refreshReviewUnseen() {
        let earliest = reviewGuides?.filter(\.isListed).compactMap(\.unseenAt).min()
        if unseenReplyAt != earliest { unseenReplyAt = earliest }
    }
}

/// The tab each goal was last shown on in a window (#197, #229), so switching
/// between goals brings each one back on its own tab (Canvas on one goal,
/// Discussion on another) instead of carrying the current tab over. Reviews are
/// sidebar items of their own since #309, not a tab.
public struct GoalTabMemory: Equatable, Sendable {
    public static let discussion = "Discussion"
    /// Goal ID → the tab it was last shown on (`GoalTab`'s raw value).
    public private(set) var tabs: [String: String] = [:]
    public init() {}
    public mutating func shown(_ goalID: String, tab: String) { tabs[goalID] = tab }
    /// The tab arriving at a goal shows: the one it was left on, Discussion if
    /// it hasn't been shown in this window yet.
    public func tab(for goalID: String) -> String { tabs[goalID] ?? Self.discussion }
}

/// Whether a window's agent panel is shown as it moves between pages (#318). A
/// review opens with the panel collapsed, every time it's switched to, even from
/// another review; the panel can be shown there and stays until the next switch.
/// Leaving reviews for any other page brings the panel back as it was last left
/// away from reviews, so reviews don't change the panel kept for goals.
public struct AgentPanelMemory: Equatable, Sendable {
    /// The panel as it was last left on a page that isn't a review.
    public private(set) var elsewhere: Bool
    public init(shown: Bool) { elsewhere = shown }
    /// Whether the panel shows after changing pages or reopening a review
    /// in place, given whether it shows now.
    public mutating func moved(fromReview: Bool, toReview: Bool, shown: Bool) -> Bool {
        if !fromReview { elsewhere = shown }
        if toReview { return false }
        return fromReview ? elsewhere : shown
    }
    /// Something that opens a page with the panel shown (an agent's question,
    /// say) keeps it shown there, even when it leaves a review to get there.
    public mutating func shownElsewhere() { elsewhere = true }
}
