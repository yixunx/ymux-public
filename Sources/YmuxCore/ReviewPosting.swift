import Foundation
import YmuxProtocol

/// Posting the reviewer's comments to the pull request (#452): their own comments kept to post
/// and the agent comments they adopted, as one GitHub review with the host's `gh` login. Line
/// comments go on the diff where GitHub has their lines; everything else goes in the review's
/// body. The reviewer confirms the plan first, and only the comments themselves are posted,
/// never their threads.
public typealias ReviewPostPlan = HostAPI.ReviewPostPlan
public typealias ReviewPostItem = HostAPI.ReviewPostItem
public typealias ReviewPostResult = HostAPI.ReviewPostResult

/// Runs `gh` with arguments and optional standard input, returning its output.
typealias GitHubRun = @Sendable (_ arguments: [String], _ input: Data?) throws -> Data

enum ReviewPosting {
    /// A changed file of the pull request, as GitHub's files API lists it.
    struct PullFile: Equatable, Sendable {
        var path: String
        var previousPath: String?
        /// The file's hunks; nil when GitHub leaves them out (binary, or too large).
        var patch: String?
    }
    /// The pull request as GitHub has it now.
    struct Fetched: Sendable {
        var pullRequest: ReviewPullRequest
        var head: String
        var open: Bool
        var files: [PullFile]
        var login: String?
    }

    // MARK: The diff GitHub can take line comments on

    /// One side of a file's hunks: each line GitHub shows (context and changed) by number,
    /// with its text and the hunk it is in. Comments must stay within one hunk.
    struct SideLines: Equatable {
        var lines: [Int: (text: String, hunk: Int)] = [:]
        static func == (a: Self, b: Self) -> Bool { a.lines.mapValues { "\($0.hunk)|\($0.text)" } == b.lines.mapValues { "\($0.hunk)|\($0.text)" } }
    }
    /// Reads a files API `patch`: the head side (`RIGHT`: context and added lines) and the base
    /// side (`LEFT`: context and removed lines).
    static func sides(_ patch: String) -> (right: SideLines, left: SideLines) {
        var right = SideLines(), left = SideLines()
        var old = 0, new = 0, hunk = -1
        for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            if line.hasPrefix("@@") {
                // @@ -a,b +c,d @@ heading
                let parts = line.split(separator: " ")
                guard parts.count >= 3, let o = Int(parts[1].dropFirst().split(separator: ",").first ?? ""), let n = Int(parts[2].dropFirst().split(separator: ",").first ?? "") else { hunk = -1; continue }
                old = o; new = n; hunk += 1
                continue
            }
            guard hunk >= 0, let mark = line.first else { continue }
            let text = String(line.dropFirst())
            switch mark {
            case "+": right.lines[new] = (text, hunk); new += 1
            case "-": left.lines[old] = (text, hunk); old += 1
            case " ": right.lines[new] = (text, hunk); left.lines[old] = (text, hunk); new += 1; old += 1
            default: continue // "\ No newline at end of file"
            }
        }
        return (right, left)
    }

    /// Where an anchor's lines are on one side of the pull request's diff: the run of lines
    /// whose text is the anchor's quoted lines, all in one hunk, nearest to where they were.
    /// Nil when they aren't there (changed since, or outside the diff).
    static func locate(_ anchor: ReviewAnchor, in side: SideLines) -> ClosedRange<Int>? {
        let wanted = anchor.lines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        let count = max(wanted.count, anchor.end - anchor.start + 1)
        func fits(_ start: Int) -> Bool {
            guard let first = side.lines[start] else { return false }
            for k in 0..<count {
                guard let line = side.lines[start + k], line.hunk == first.hunk else { return false }
                if k < wanted.count, line.text != wanted[k] { return false }
            }
            return true
        }
        if fits(anchor.start) { return anchor.start...(anchor.start + count - 1) }
        guard !wanted.isEmpty else { return nil }
        let starts = side.lines.keys.filter { side.lines[$0]?.text == wanted[0] && fits($0) }
        guard let best = starts.min(by: { (abs($0 - anchor.start), $0) < (abs($1 - anchor.start), $1) }) else { return nil }
        return best...(best + count - 1)
    }

    // MARK: The plan

    /// The review that would post `comments` (each waiting to be posted) of `guide` to the
    /// pull request whose head is `commit`. `attached` says whether a text links files the
    /// reviewer attached, which GitHub won't get.
    static func plan(guide: ReviewGuide, comments: [ReviewComment], pullRequest: ReviewPullRequest, commit: String, open: Bool, files: [PullFile], login: String?,
                     attached: (String) -> Bool = { !LedgerMarkdown.attachmentTargets(in: $0).isEmpty }) -> ReviewPostPlan {
        let byPath = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let byPrevious = Dictionary(files.compactMap { f in f.previousPath.map { ($0, f) } }, uniquingKeysWith: { a, _ in a })
        var sidesCache: [String: (right: SideLines, left: SideLines)] = [:]
        func sides(_ file: PullFile) -> (right: SideLines, left: SideLines)? {
            guard let patch = file.patch else { return nil }
            if let cached = sidesCache[file.path] { return cached }
            let read = Self.sides(patch); sidesCache[file.path] = read
            return read
        }
        // Summary, steps in order, step texts, then lines by file and line: the order GitHub's body reads well in.
        func rank(_ c: ReviewComment) -> (Int, Int, String, Int, Date) {
            let version = guide.version(c.version)
            let step = c.stepID.flatMap { version?.stepNumber($0) } ?? 0
            if c.isOnSummary { return (0, 0, "", 0, c.createdAt) }
            if let anchor = c.anchor { return anchor.isText ? (2, step, "", anchor.start, c.createdAt) : (3, 0, anchor.file, anchor.start, c.createdAt) }
            return (1, step, "", 0, c.createdAt)
        }
        let ordered = comments.sorted { rank($0) < rank($1) }
        var items: [ReviewPostItem] = [], blocks: [String] = [], warnings: [String] = []
        for comment in ordered {
            let text = comment.textToPost
            var item = ReviewPostItem(commentID: comment.id, text: text, location: location(comment, guide: guide))
            if attached(text) { warnings.append("\(item.location): attached files aren't uploaded to GitHub; their links are posted as text.") }
            if let anchor = comment.anchor, !anchor.isText {
                let file = byPath[anchor.file] ?? (anchor.side == "old" ? byPrevious[anchor.file] : nil)
                let side = anchor.side == "old" ? "LEFT" : "RIGHT"
                if let file, let read = sides(file), let range = locate(anchor, in: side == "LEFT" ? read.left : read.right) {
                    item.path = file.path; item.side = side; item.line = range.upperBound
                    if range.lowerBound != range.upperBound { item.startLine = range.lowerBound }
                    if range.lowerBound != anchor.start { item.note = "Moved to line \(range.lowerBound): the code changed since you commented." }
                } else {
                    item.note = file == nil ? "\(anchor.file) isn't changed in the pull request, so it goes in the review's body."
                        : file?.patch == nil ? "GitHub doesn't show this file's diff, so it goes in the review's body."
                        : anchor.head == commit ? "These lines aren't in the pull request's diff, so it goes in the review's body."
                        : "These lines changed since you commented or aren't in the pull request's diff, so it goes in the review's body."
                }
            }
            if item.path == nil { blocks.append(bodyBlock(comment, text: text, guide: guide)) }
            items.append(item)
        }
        // Line comments by where they land now: one that moved sits among its new neighbors.
        let placed = { (i: ReviewPostItem) -> (String, Int)? in
            guard let anchor = ordered.first(where: { $0.id == i.commentID })?.anchor, !anchor.isText else { return nil }
            return (anchor.file, i.startLine ?? i.line ?? anchor.start)
        }
        if let first = items.firstIndex(where: { placed($0) != nil }) {
            let tail = items[first...].enumerated().sorted { a, b in
                let x = placed(a.element)!, y = placed(b.element)!
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
            items.replaceSubrange(first..., with: tail)
        }
        if !open { warnings.insert("The pull request is closed; GitHub still takes a review on it.", at: 0) }
        let marker = "<!-- ymux-review-post \(markerID(guideID: guide.id, commentIDs: items.map(\.commentID))) -->"
        return ReviewPostPlan(guideID: guide.id, pullRequest: pullRequest.url, label: pullRequest.label, commit: commit, login: login, items: items,
                              body: blocks.joined(separator: "\n\n---\n\n"), marker: marker, warnings: warnings)
    }

    /// Where the comment was written, for the confirmation.
    static func location(_ comment: ReviewComment, guide: ReviewGuide) -> String {
        let version = guide.version(comment.version)
        let step = comment.stepID.flatMap { id in version?.stepNumber(id) }
        if comment.isOnSummary { return "Summary" }
        if let anchor = comment.anchor {
            let lines = anchor.start == anchor.end ? "line \(anchor.start)" : "lines \(anchor.start)–\(anchor.end)"
            if anchor.isText { return (step.map { "Step \($0) text" } ?? "Step text") + ", " + lines }
            return anchor.file + " " + (anchor.side == "old" ? "removed " : "") + lines
        }
        return step.map { n in "Step \(n)" + ((version?.steps[n - 1].title).map { ": " + $0 } ?? "") } ?? "A step"
    }

    /// A comment as the review's body has it: the text, with what it's about when that isn't
    /// the change as a whole. Only the comment: its thread stays in ymux.
    static func bodyBlock(_ comment: ReviewComment, text: String, guide: ReviewGuide) -> String {
        guard let anchor = comment.anchor else {
            if comment.isOnSummary { return text }
            let files = comment.stepID.flatMap { guide.version(comment.version)?.step($0) }.map(Coordinator.stepFiles) ?? []
            guard !files.isEmpty else { return text }
            let named = files.prefix(3).map { "`\($0)`" }.joined(separator: ", ") + (files.count > 3 ? " and \(files.count - 3) more" : "")
            return "On " + named + ":\n\n" + text
        }
        if anchor.isText { return anchor.lines.map { "> " + $0 }.joined(separator: "\n") + "\n\n" + text }
        let lines = anchor.start == anchor.end ? "line \(anchor.start)" : "lines \(anchor.start)–\(anchor.end)"
        let removed = anchor.side == "old"
        let fence = String(repeating: "`", count: max(3, longestBacktickRun(anchor.lines) + 1))
        let quoted = anchor.lines.map { (removed ? "-" : "") + $0 }.joined(separator: "\n")
        return "`\(anchor.file)` \(removed ? "removed " : "")\(lines):\n\n" + fence + (removed ? "diff" : "") + "\n" + quoted + "\n" + fence + "\n\n" + text
    }
    private static func longestBacktickRun(_ lines: [String]) -> Int {
        var best = 0
        for line in lines { var run = 0; for ch in line { run = ch == "`" ? run + 1 : 0; best = max(best, run) } }
        return best
    }

    /// A stable name for one set of comments: the same comments give the same marker, so a
    /// second try finds the first one's review. FNV-1a, which Linux has without CryptoKit.
    static func markerID(guideID: String, commentIDs: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (guideID + "|" + commentIDs.sorted().joined(separator: ",")).utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(hash, radix: 16)
    }

    /// The JSON for `POST /repos/{owner}/{repo}/pulls/{n}/reviews`: an event-COMMENT review on
    /// `commit` with the line comments and the body. The marker goes at the end of the body,
    /// or of the first line comment when there is no body.
    static func request(_ plan: ReviewPostPlan) throws -> Data {
        var comments: [Object] = plan.items.compactMap { item in
            guard let path = item.path, let line = item.line, let side = item.side else { return nil }
            var entry: Object = ["path": path, "line": line, "side": side, "body": item.text]
            if let start = item.startLine, start != line { entry["start_line"] = start; entry["start_side"] = side }
            return entry
        }
        var body = plan.body
        if body.isEmpty, !comments.isEmpty { comments[0]["body"] = string(comments[0]["body"]) + "\n\n" + plan.marker }
        else { body += (body.isEmpty ? "" : "\n\n") + plan.marker }
        var review: Object = ["commit_id": plan.commit, "event": "COMMENT", "body": body]
        if !comments.isEmpty { review["comments"] = comments }
        return try JSONSerialization.data(withJSONObject: review, options: [.sortedKeys])
    }

    // MARK: GitHub

    static func apiPath(_ pr: ReviewPullRequest) throws -> (path: String, host: String) {
        guard let repository = pr.repository else { throw YmuxError.message("\(pr.url) isn't a GitHub pull request link") }
        return ("repos/\(repository.owner)/\(repository.name)/pulls/\(pr.number)", repository.host)
    }
    /// Each object of a list endpoint, read page by page (`--jq '.[]'` prints one per line).
    static func list(_ endpoint: String, host: String, run: GitHubRun) throws -> [Object] {
        let output = try run(["api", "--paginate", endpoint + "?per_page=100", "--hostname", host, "--jq", ".[]"], nil)
        return String(decoding: output, as: UTF8.self).split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Object
        }
    }
    static func fetch(_ pr: ReviewPullRequest, run: GitHubRun) throws -> Fetched {
        let (path, host) = try apiPath(pr)
        let output = try run(["api", path, "--hostname", host], nil)
        guard let json = (try? JSONSerialization.jsonObject(with: output)) as? Object, let head = (json["head"] as? Object)?["sha"] as? String, !head.isEmpty else {
            throw YmuxError.message("GitHub didn't return \(pr.label)'s head commit")
        }
        let files = try list(path + "/files", host: host, run: run).compactMap { file -> PullFile? in
            guard let name = file["filename"] as? String else { return nil }
            return PullFile(path: name, previousPath: file["previous_filename"] as? String, patch: file["patch"] as? String)
        }
        let login = (try? run(["api", "user", "--hostname", host, "--jq", ".login"], nil)).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        return Fetched(pullRequest: pr, head: head, open: (json["state"] as? String) != "closed", files: files, login: login?.isEmpty == false ? login : nil)
    }
    /// The link of a review or review comment on the pull request that carries `marker`: one an
    /// earlier try posted.
    static func findPosted(_ marker: String, pr: ReviewPullRequest, run: GitHubRun) throws -> String? {
        let (path, host) = try apiPath(pr)
        for endpoint in [path + "/reviews", path + "/comments"] {
            if let found = try list(endpoint, host: host, run: run).first(where: { ($0["body"] as? String)?.contains(marker) == true }) {
                return (found["html_url"] as? String) ?? pr.url
            }
        }
        return nil
    }
    /// Posts the review and returns its link.
    static func post(_ plan: ReviewPostPlan, pr: ReviewPullRequest, run: GitHubRun) throws -> String {
        let (path, host) = try apiPath(pr)
        let output = try run(["api", "--method", "POST", path + "/reviews", "--hostname", host, "--input", "-"], try request(plan))
        let json = (try? JSONSerialization.jsonObject(with: output)) as? Object
        return (json?["html_url"] as? String) ?? pr.url
    }
    /// What the reviewer can do about GitHub's refusal, after its message.
    static func explain(_ error: Error) -> String {
        let text = error.localizedDescription
        if text.contains("gh isn't installed") { return text + ". Install GitHub CLI and run gh auth login on this host." }
        if text.contains("auth login") || text.contains("HTTP 401") { return text + " Run gh auth login on this host, then post again." }
        if text.lowercased().contains("pending review") { return text + " You have a pending review on GitHub: submit or discard it there, then post again." }
        if text.contains("HTTP 422") { return text + ". GitHub may have refused a line that moved: check the comments and post again." }
        return text
    }
}

// MARK: - The reviewer's actions

extension Coordinator {
    /// The `gh` that posting uses: a test's stand-in, else the CLI found on this host.
    func gitHubRunner(timeout: TimeInterval = 120) -> GitHubRun {
        if let gitHubRunOverride { return gitHubRunOverride }
        let executable = GitHubCLI.executable(override: ghExecutable)
        return { arguments, input in
            guard let executable else { throw YmuxError.message("gh isn't installed in /opt/homebrew/bin, /usr/local/bin, /usr/bin or /bin") }
            return try GitHubCLI.run(executable, arguments, input: input, timeout: timeout)
        }
    }

    /// The comments of a guide waiting to be posted (#212), in the order the guide has them.
    public static func commentsToPost(_ guide: ReviewGuide) -> [ReviewComment] { guide.comments.filter(\.awaitsPosting) }

    /// What Post would send (#452): the guide's comments waiting to be posted, placed on the
    /// pull request as GitHub has it now. The pull request is the guide's (someone else's), else
    /// the one whose head is the checkout's. Reads GitHub; posts nothing.
    public func prepareReviewPost(guideID: String) async throws -> ReviewPostPlan {
        guard let guide = reviewGuide(guideID) else { throw YmuxError.message("This guide is no longer available") }
        let comments = Self.commentsToPost(guide)
        guard !comments.isEmpty else { throw YmuxError.message("No comments are waiting to be posted") }
        let fetched = try await fetchPullRequest(guide)
        return ReviewPosting.plan(guide: guide, comments: comments, pullRequest: fetched.pullRequest, commit: fetched.head, open: fetched.open, files: fetched.files, login: fetched.login)
    }

    private func fetchPullRequest(_ guide: ReviewGuide) async throws -> ReviewPosting.Fetched {
        let run = gitHubRunner(), known = guide.pullRequest, worktree = guide.worktree
        do {
            return try await Task.detached(priority: .userInitiated) {
                guard let pr = try known ?? GitWorktree.pullRequest(forCheckout: worktree, timeout: 30) else {
                    throw YmuxError.message("ymux found no pull request for this checkout. Push the branch and open one, then post again.")
                }
                return try ReviewPosting.fetch(pr, run: run)
            }.value
        } catch { throw YmuxError.message(ReviewPosting.explain(error)) }
    }

    /// Posts what the reviewer confirmed (#452) as one GitHub review, and marks those comments
    /// posted with its link. The plan is made again first: when a comment, the pull request's
    /// head or where a comment goes changed, nothing is posted and the reviewer checks again.
    /// A review an earlier try posted (found by its marker) isn't posted twice.
    public func postReviewComments(_ confirmed: ReviewPostPlan, now: Date = Date()) async throws -> ReviewPostResult {
        let guideID = confirmed.guideID
        try ensureGuideNotMoving(guideID)
        guard !reviewPostsRunning.contains(guideID) else { throw YmuxError.message("These comments are being posted already") }
        reviewPostsRunning.insert(guideID)
        defer { reviewPostsRunning.remove(guideID) }
        guard let guide = reviewGuide(guideID) else { throw YmuxError.message("This guide is no longer available") }
        let ids = confirmed.items.map(\.commentID)
        guard !ids.isEmpty else { throw YmuxError.message("There's nothing to post") }
        var comments: [ReviewComment] = []
        for id in ids {
            guard let comment = guide.comment(id) else { throw YmuxError.message("A comment was deleted since you checked them; check them again") }
            comments.append(comment)
        }
        // Posted already (by an earlier try whose answer came late): nothing to do.
        if comments.allSatisfy({ $0.postedAt != nil }) { return ReviewPostResult(posted: 0, url: comments.first?.postedURL, found: true) }
        guard comments.allSatisfy(\.awaitsPosting) else { throw YmuxError.message("Some of these comments were posted or taken off the list since you checked them; check them again") }
        let fetched = try await fetchPullRequest(guide)
        guard let current = reviewGuide(guideID) else { throw YmuxError.message("This guide is no longer available") }
        let fresh = ReviewPosting.plan(guide: current, comments: ids.compactMap { current.comment($0) }.filter(\.awaitsPosting), pullRequest: fetched.pullRequest,
                                       commit: fetched.head, open: fetched.open, files: fetched.files, login: fetched.login)
        guard fresh.pullRequest == confirmed.pullRequest else { throw YmuxError.message("The pull request changed since you checked; check the comments again") }
        guard fresh.commit == confirmed.commit else { throw YmuxError.message("\(fresh.label) has new commits since you checked; check the comments again to see where they go") }
        guard fresh.items == confirmed.items, fresh.body == confirmed.body, fresh.marker == confirmed.marker else {
            throw YmuxError.message("The comments changed since you checked them; check them again")
        }
        let run = gitHubRunner(), pr = fetched.pullRequest
        // A review an earlier try posted carries the same marker.
        let earlier = try await Task.detached { try ReviewPosting.findPosted(fresh.marker, pr: pr, run: run) }.value
        if let earlier {
            try await recordReviewCommentsPosted(ids, url: earlier, now: now)
            return ReviewPostResult(posted: ids.count, url: earlier, found: true)
        }
        let url: String
        do {
            url = try await Task.detached { try ReviewPosting.post(fresh, pr: pr, run: run) }.value
        } catch {
            // The review may have gone out though gh's answer didn't come back.
            if let found = try? await Task.detached(operation: { try ReviewPosting.findPosted(fresh.marker, pr: pr, run: run) }).value {
                try await recordReviewCommentsPosted(ids, url: found, now: now)
                return ReviewPostResult(posted: ids.count, url: found, found: true)
            }
            throw YmuxError.message("Nothing was posted. " + ReviewPosting.explain(error))
        }
        do { try await recordReviewCommentsPosted(ids, url: url, now: now) } catch {
            throw YmuxError.message("Posted on GitHub, but ymux couldn't save that: \(error.localizedDescription). Posting again finds the review and doesn't post it twice.")
        }
        return ReviewPostResult(posted: ids.count, url: url, found: false)
    }

    /// Marks comments posted (#212, #452), with the link where they went: they show as posted and
    /// resolved. Comments posted already keep their first link. Saved before answering, so a
    /// caller told they're marked won't post them again; a failed save takes the marks back.
    func recordReviewCommentsPosted(_ ids: [String], url: String?, now: Date) async throws {
        var before: [String: ReviewComment] = [:]
        for id in Set(ids) {
            guard let p = reviewCommentPosition(id) else { continue }
            let comment = state.goals![p.goal].reviewGuides![p.guide].comments[p.comment]
            guard comment.postedAt == nil else { continue }
            before[id] = comment
            state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedAt = now
            state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedURL = url
            if comment.resolvedAt == nil { state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].resolvedAt = now }
            state.goals?[p.goal].reviewGuides?[p.guide].updatedAt = now
        }
        guard !before.isEmpty else { return }
        do { try await persistDurably("review.comments_posted") } catch {
            for (id, comment) in before {
                guard let p = reviewCommentPosition(id) else { continue }
                state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedAt = comment.postedAt
                state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].postedURL = comment.postedURL
                state.goals?[p.goal].reviewGuides?[p.guide].comments[p.comment].resolvedAt = comment.resolvedAt
            }
            throw error
        }
    }
}
