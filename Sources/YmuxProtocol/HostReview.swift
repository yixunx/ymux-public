import Foundation

/// Guided review of a host's checkouts (feature `review`, protocol 2; docs/host-api.md,
/// "Review (v2)"). The lead's review tools run on the host, so the guides, the checkout
/// and its git are there; a Mac client shows the Review tab from these reads and acts
/// on it with these commands.
///
/// The guides themselves travel in `WorkspaceGoal.reviewGuides`, each as the JSON the
/// host stores (`ReviewGuide`, YmuxCore), so a field the guide gains reaches the client
/// without changing this file. What the page reads from git (`review.source`) is mirrored
/// here field by field, because it is built for the request and never stored.
extension HostAPI {
    // MARK: Reads

    /// `review.source`: the git part of what the Review tab shows for one guide version,
    /// read on the host: the diff from the version's base to the head shown, file contents
    /// around the changes, uncommitted changes, and the reply commits the reviewer opened.
    /// The client numbers the diff's units and highlights it itself.
    public struct ReviewSourceQuery: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String
        /// The guide version; nil for the latest.
        public var version: Int?
        /// Untracked files to read in full.
        public var load: [String]
        /// Reply commits whose own changes to include; only commits a reply names count.
        public var commits: [String]
        /// False: leave out the working-tree scan for uncommitted changes, which takes seconds
        /// in a large checkout; the answer says `uncommittedPending` (feature
        /// `review.source.workingTree`, #291). Nil or true: read everything.
        public var workingTree: Bool?
        public init(goalID: String, guideID: String, version: Int? = nil, load: [String] = [], commits: [String] = [], workingTree: Bool? = nil) {
            self.goalID = goalID; self.guideID = guideID; self.version = version; self.load = load; self.commits = commits; self.workingTree = workingTree
        }
    }

    /// A Mac's open reviews and unsent composers. The host forgets these on disconnect.
    public struct ReviewPresence: Codable, Sendable, Equatable {
        public var sequence: Int
        public var viewing: [String]
        public var drafts: [String]
        public init(sequence: Int, viewing: [String], drafts: [String]) {
            self.sequence = sequence; self.viewing = viewing; self.drafts = drafts
        }
    }

    public struct ReviewAvailabilityQuery: Codable, Sendable {
        public var guideID: String
        public init(guideID: String) { self.guideID = guideID }
    }

    public struct ReviewAvailability: Codable, Sendable {
        public var available: Bool
        public init(available: Bool) { self.available = available }
    }

    /// Parses the review links in discussion posts and human actions.
    public static func reviewGuideID(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "ymux", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.host?.lowercased() == "review", parts.path.isEmpty || parts.path == "/",
              parts.user == nil, parts.password == nil, parts.port == nil, let items = parts.queryItems,
              items.count == 1, items[0].name == "guide", let id = items[0].value, (1...64).contains(id.count),
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return id
    }

    /// `review.pullRequest` identifies a guide whose checkout the host will query.
    public struct ReviewPullRequestQuery: Codable, Sendable, Equatable {
        public var goalID: String
        public var guideID: String
        public init(goalID: String, guideID: String) { self.goalID = goalID; self.guideID = guideID }
    }

    /// A display-only link from `review.pullRequest`. The result is null when no PR matches.
    public struct ReviewPullRequest: Codable, Sendable, Equatable {
        public var url: String
        public var number: Int
        public init(url: String, number: Int) { self.url = url; self.number = number }
    }

    /// One run of changed lines, as git's `-U0` diff gives it.
    public struct ReviewHunk: Codable, Sendable, Equatable {
        public var oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
        public var removed: [String], added: [String]
        public var oldMissingNewline: Bool?, newMissingNewline: Bool?
        public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, removed: [String], added: [String], oldMissingNewline: Bool? = nil, newMissingNewline: Bool? = nil) {
            self.oldStart = oldStart; self.oldCount = oldCount; self.newStart = newStart; self.newCount = newCount; self.removed = removed; self.added = added
            self.oldMissingNewline = oldMissingNewline; self.newMissingNewline = newMissingNewline
        }
    }

    /// A changed file. `status` is added, deleted, modified, renamed or copied. Flags are
    /// sent only when true.
    public struct ReviewFile: Codable, Sendable, Equatable {
        public var path: String
        public var oldPath: String?
        public var status: String
        public var binary: Bool?
        public var oldMode: String?, newMode: String?
        public var oldBlob: String?, newBlob: String?
        public var hunks: [ReviewHunk]
        /// An untracked file (uncommitted changes only).
        public var untracked: Bool?
        /// An untracked text file that wasn't read (too large, or past the budget): its line count.
        public var unloadedLines: Int?
        public var byteSize: Int?
        public var symlink: Bool?
        /// Why an entry has no lines to show, such as an untracked folder.
        public var notice: String?
        public init(path: String, oldPath: String? = nil, status: String, binary: Bool? = nil, oldMode: String? = nil, newMode: String? = nil, oldBlob: String? = nil, newBlob: String? = nil,
                    hunks: [ReviewHunk] = [], untracked: Bool? = nil, unloadedLines: Int? = nil, byteSize: Int? = nil, symlink: Bool? = nil, notice: String? = nil) {
            self.path = path; self.oldPath = oldPath; self.status = status; self.binary = binary; self.oldMode = oldMode; self.newMode = newMode
            self.oldBlob = oldBlob; self.newBlob = newBlob; self.hunks = hunks; self.untracked = untracked; self.unloadedLines = unloadedLines
            self.byteSize = byteSize; self.symlink = symlink; self.notice = notice
        }
    }

    /// A reply commit's own change, or why it can't be shown.
    public struct ReviewCommitDiff: Codable, Sendable, Equatable {
        public var files: [ReviewFile]?
        public var error: String?
        public init(files: [ReviewFile]? = nil, error: String? = nil) { self.files = files; self.error = error }
    }

    /// `review.source`'s result. With `error` set the diff couldn't be read (the page then
    /// says so); `notes` are problems that leave part of the page incomplete.
    public struct ReviewSource: Codable, Sendable, Equatable {
        public var guideID: String
        public var version: Int
        public var isLatest: Bool
        public var worktree: String
        /// The head shown: the version's own, unless its commit is gone from the checkout.
        public var head: String
        public var branch: String?
        public var checkoutHead: String?
        public var commitsSince: Int?
        public var rewritten: Bool
        public var uncommittedSince: Int
        /// The committed change from the version's base to `head`.
        public var files: [ReviewFile]
        /// Path → its lines at `head`.
        public var contents: [String: [String]]
        /// Changes not in any commit and their working-folder lines (latest version only).
        public var uncommitted: [ReviewFile]?
        public var uncommittedContents: [String: [String]]
        public var error: String?
        public var notes: [String]
        /// Reply commit → its change.
        public var commits: [String: ReviewCommitDiff]
        /// True when the query left out the working-tree scan (`workingTree` false) for the
        /// latest version: `uncommitted` and `uncommittedSince` aren't read yet.
        public var uncommittedPending: Bool?
        public init(guideID: String, version: Int, isLatest: Bool, worktree: String, head: String, branch: String? = nil, checkoutHead: String? = nil, commitsSince: Int? = nil,
                    rewritten: Bool = false, uncommittedSince: Int = 0, files: [ReviewFile] = [], contents: [String: [String]] = [:], uncommitted: [ReviewFile]? = nil,
                    uncommittedContents: [String: [String]] = [:], error: String? = nil, notes: [String] = [], commits: [String: ReviewCommitDiff] = [:], uncommittedPending: Bool? = nil) {
            self.guideID = guideID; self.version = version; self.isLatest = isLatest; self.worktree = worktree; self.head = head; self.branch = branch
            self.checkoutHead = checkoutHead; self.commitsSince = commitsSince; self.rewritten = rewritten; self.uncommittedSince = uncommittedSince
            self.files = files; self.contents = contents; self.uncommitted = uncommitted; self.uncommittedContents = uncommittedContents
            self.error = error; self.notes = notes; self.commits = commits; self.uncommittedPending = uncommittedPending
        }
        /// File contents a host reads for one response (the Mac reads up to 32 MB from its own disk).
        public static let contentBudget = 8 * 1024 * 1024
        /// The most a response carries, roughly (text bytes); a larger one drops the contents,
        /// and one that is still larger is an error. Well under a line's 64 MB limit
        /// (`StreamHostConnection.maximumLine`); the client's timeout allows for it.
        public static let maximumBytes = 24 * 1024 * 1024
    }

    /// `review.media`: part of a picture or video a goal's guide shows, by its stored name
    /// (`<sha256>.<png|jpg|gif|svg|mp4>`). The result is an `AttachmentChunk` whose `path`
    /// is the name; read on from `offset + data.count` until `size`.
    public struct ReviewMediaQuery: Codable, Sendable, Equatable {
        public var goalID: String; public var name: String; public var offset: Int?; public var length: Int?
        public init(goalID: String, name: String, offset: Int? = nil, length: Int? = nil) { self.goalID = goalID; self.name = name; self.offset = offset; self.length = length }
    }

    // MARK: Commands

    /// Lines a comment is on: `side` "new" (at `head`) or "old" (removed lines).
    public struct ReviewAnchor: Codable, Sendable, Equatable {
        public var file: String; public var side: String; public var start: Int; public var end: Int; public var head: String; public var lines: [String]
        public init(file: String, side: String, start: Int, end: Int, head: String, lines: [String]) { self.file = file; self.side = side; self.start = start; self.end = end; self.head = head; self.lines = lines }
    }
    /// `review.comment`: a comment on lines, a step (`stepID` without `anchor`) or the
    /// summary (neither), sent to the lead, or with `keep` saved to post later. `posted` or
    /// `kept`; `entryID` is the comment's ID, which is the `requestID`.
    public struct ReviewCommentPost: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String; public var version: Int
        public var stepID: String?; public var anchor: ReviewAnchor?
        /// The step's context excerpt the lines were picked in.
        public var context: Int?
        public var text: String; public var keep: Bool?; public var requestID: String
        public init(goalID: String, guideID: String, version: Int, stepID: String? = nil, anchor: ReviewAnchor? = nil, context: Int? = nil, text: String, keep: Bool? = nil, requestID: String) {
            self.goalID = goalID; self.guideID = guideID; self.version = version; self.stepID = stepID; self.anchor = anchor; self.context = context
            self.text = text; self.keep = keep; self.requestID = requestID
        }
    }
    /// `review.reply`: the reviewer's reply in a comment's thread, sent to the lead. `replied`;
    /// `entryID` is the reply's ID, which is the `requestID`.
    public struct ReviewReplyPost: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String; public var commentID: String; public var text: String; public var requestID: String
        public init(goalID: String, guideID: String, commentID: String, text: String, requestID: String) { self.goalID = goalID; self.guideID = guideID; self.commentID = commentID; self.text = text; self.requestID = requestID }
    }
    /// `review.sendKept`: sends a comment kept to post later to the lead after all. `sent`;
    /// `duplicate` when it isn't kept any more (it was sent).
    public struct ReviewKeptSend: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String; public var commentID: String; public var requestID: String
        public init(goalID: String, guideID: String, commentID: String, requestID: String) { self.goalID = goalID; self.guideID = guideID; self.commentID = commentID; self.requestID = requestID }
    }
    /// `review.requestUpdate`: asks the lead for a new version of the guide; `detail` says
    /// what changed. `requested`; `duplicate` while an earlier request waits for its version.
    public struct ReviewUpdateRequest: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String; public var detail: String; public var requestID: String
        public init(goalID: String, guideID: String, detail: String, requestID: String) { self.goalID = goalID; self.guideID = guideID; self.detail = detail; self.requestID = requestID }
    }
    /// `review.edit` (feature `review.edit`, #285): new text for a comment waiting to be posted,
    /// the reviewer's own kept comment or their wording for an adopted agent comment. `edited`,
    /// with `duplicate` when it already has that text.
    public struct ReviewCommentEdit: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String; public var commentID: String; public var text: String; public var requestID: String
        public init(goalID: String, guideID: String, commentID: String, text: String, requestID: String) { self.goalID = goalID; self.guideID = guideID; self.commentID = commentID; self.text = text; self.requestID = requestID }
    }
    /// `review.set`: the reviewer's own state, which sets a value and so is idempotent.
    /// `updated`, with `duplicate` when it already had that value. `change` is one of:
    /// - `resolved` (`commentID`, `on`), `adopted` (`commentID`, `on`), `dismissed` (`commentID`);
    /// - `deleted` (`commentID`; feature `review.edit`, #286): the reviewer's own comment kept to post;
    /// - `viewed` (`stepID`, "summary" for the summary; `fingerprint`, nil for not viewed);
    /// - `removed` (`on`): the guide off the Review tab's list, or back; `shown`: the guide the tab shows;
    /// - `repliesSeen`: the goal's unseen review replies were seen (the guide isn't used);
    /// - `renamed` (`name`, none to reset; feature `review.names`, #320): the reviewer's name for the review;
    /// - `hidden` (`on`; feature `review.hide`, #323): the review off the sidebar, or back.
    public struct ReviewChange: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String; public var change: String
        public var commentID: String?; public var stepID: String?; public var on: Bool?; public var fingerprint: String?
        public var name: String?
        public var requestID: String
        public init(goalID: String, guideID: String, change: String, commentID: String? = nil, stepID: String? = nil, on: Bool? = nil, fingerprint: String? = nil, name: String? = nil, requestID: String) {
            self.goalID = goalID; self.guideID = guideID; self.change = change; self.commentID = commentID; self.stepID = stepID; self.on = on; self.fingerprint = fingerprint; self.name = name; self.requestID = requestID
        }
    }

    /// `review.reorder` (feature `review.reorder`): compare the complete guide order and save.
    public struct ReviewReorder: Codable, Sendable, Equatable {
        public var goalID: String; public var guideIDs: [String]; public var expectedOrder: [String]; public var requestID: String
        public init(goalID: String, guideIDs: [String], expectedOrder: [String], requestID: String) {
            self.goalID = goalID; self.guideIDs = guideIDs; self.expectedOrder = expectedOrder; self.requestID = requestID
        }
    }

    /// A review command as `HostClient` queues it (`HostClient.Command.review`).
    public enum ReviewCommand: Codable, Sendable, Equatable {
        case comment(ReviewCommentPost), reply(ReviewReplyPost), sendKept(ReviewKeptSend), requestUpdate(ReviewUpdateRequest), set(ReviewChange), edit(ReviewCommentEdit), reorder(ReviewReorder)
        /// Feature `review.post` (#452).
        case proofread(ReviewProofreadRequest)
        public var requestID: String {
            switch self {
            case .comment(let p): p.requestID
            case .reply(let p): p.requestID
            case .sendKept(let p): p.requestID
            case .requestUpdate(let p): p.requestID
            case .set(let p): p.requestID
            case .edit(let p): p.requestID
            case .reorder(let p): p.requestID
            case .proofread(let p): p.requestID
            }
        }
        public var goalID: String {
            switch self {
            case .comment(let p): p.goalID
            case .reply(let p): p.goalID
            case .sendKept(let p): p.goalID
            case .requestUpdate(let p): p.goalID
            case .set(let p): p.goalID
            case .edit(let p): p.goalID
            case .reorder(let p): p.goalID
            case .proofread(let p): p.goalID
            }
        }
        public var method: Method {
            switch self {
            case .comment: .reviewComment
            case .reply: .reviewReply
            case .sendKept: .reviewSendKept
            case .requestUpdate: .reviewRequestUpdate
            case .set: .reviewSet
            case .edit: .reviewEdit
            case .reorder: .reviewReorder
            case .proofread: .reviewProofread
            }
        }
        var params: any Encodable & Sendable {
            switch self {
            case .comment(let p): p
            case .reply(let p): p
            case .sendKept(let p): p
            case .requestUpdate(let p): p
            case .set(let p): p
            case .edit(let p): p
            case .reorder(let p): p
            case .proofread(let p): p
            }
        }
    }
}

extension HostClient {
    public func reportReviewPresence(_ presence: HostAPI.ReviewPresence) async throws {
        guard supports(.reviewPresence) else { return }
        let _: HostAPI.CommandResult = try await call(.reviewPresence, presence)
    }

    public func reviewIsAvailable(_ guideID: String) async throws -> Bool {
        let result: HostAPI.ReviewAvailability = try await call(.reviewAvailability, HostAPI.ReviewAvailabilityQuery(guideID: guideID))
        return result.available
    }

    /// `review.source`. Needs a connection and a host with `.review`. A large diff takes a
    /// while to arrive, so the response is given time for `ReviewSource.maximumBytes`.
    public func reviewSource(_ query: HostAPI.ReviewSourceQuery) async throws -> HostAPI.ReviewSource {
        try await call(.reviewSource, query, expecting: HostAPI.ReviewSource.maximumBytes)
    }

    /// A checkout's inferred PR link. An older host has no link to offer.
    public func reviewPullRequest(_ query: HostAPI.ReviewPullRequestQuery) async throws -> HostAPI.ReviewPullRequest? {
        guard connected, let hello else { throw ClientError.disconnected }
        guard hello.protocol >= HostAPI.Method.reviewPullRequest.version, hello.supports(.reviewPullRequest) else { return nil }
        return try await call(.reviewPullRequest, query, timeout: 15)
    }

    /// A picture or video a goal's guide shows, read whole in chunks (`review.media`).
    public func reviewMedia(goalID: String, name: String) async throws -> Data {
        var data = Data()
        while true {
            let chunk: HostAPI.AttachmentChunk = try await call(.reviewMedia, HostAPI.ReviewMediaQuery(goalID: goalID, name: name, offset: data.count), expecting: HostAPI.AttachmentChunk.maximumLength * 4 / 3)
            data += chunk.data
            if chunk.data.isEmpty || data.count >= chunk.size { return data }
        }
    }

    /// A queued command's answer, if it has one, and whether it still waits to be sent.
    public func progress(of requestID: String) -> (outcome: Outcome?, queued: Bool) {
        (outcomes[requestID], queue.contains { $0.requestID == requestID })
    }
}
