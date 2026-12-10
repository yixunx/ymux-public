import Foundation

/// Posting a review's comments to its pull request, and asking the lead to proofread them
/// (feature `review.post`, #452; docs/host-api.md, "Review (v2)"). The host posts with its own
/// `gh` login, so a goal on a remote host posts from that host.
extension HostAPI {
    /// `review.postPlan`: what Post would send for one guide's comments waiting to be posted,
    /// worked out against the pull request as GitHub has it now. Nothing is posted.
    public struct ReviewPostQuery: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String
        public init(goalID: String, guideID: String) { self.goalID = goalID; self.guideID = guideID }
    }

    /// One GitHub review, as the reviewer confirms it: line comments on the diff, and a body
    /// for everything else. `review.post` posts exactly this, or refuses when anything in it
    /// changed since.
    public struct ReviewPostPlan: Codable, Sendable, Equatable {
        public var guideID: String
        /// The pull request's link and its short label, `repo#12`.
        public var pullRequest: String
        public var label: String
        /// The commit the line comments are on: the pull request's head when the plan was made.
        public var commit: String
        /// The `gh` login that posts, when the host could read it.
        public var login: String?
        public var items: [ReviewPostItem]
        /// The review's body as posted, without the marker; empty when every comment is on a line.
        public var body: String
        /// An HTML comment posted with the review (`<!-- ymux-review-post … -->`), invisible on
        /// GitHub, by which a later try finds a review that went out before its answer came back.
        public var marker: String
        /// Things the reviewer should know before posting, such as attached files GitHub won't get.
        public var warnings: [String]
        public init(guideID: String, pullRequest: String, label: String, commit: String, login: String?, items: [ReviewPostItem], body: String, marker: String, warnings: [String]) {
            self.guideID = guideID; self.pullRequest = pullRequest; self.label = label; self.commit = commit; self.login = login
            self.items = items; self.body = body; self.marker = marker; self.warnings = warnings
        }
        public var lineCount: Int { items.filter { $0.path != nil }.count }
        public var bodyCount: Int { items.filter { $0.path == nil }.count }
    }

    /// One comment in a plan: where it goes and the text that goes there (the comment itself,
    /// never its thread's replies).
    public struct ReviewPostItem: Codable, Sendable, Equatable, Identifiable {
        public var commentID: String
        public var text: String
        /// Where it was written in the review, such as `Sources/App.swift line 12`, `Step 2` or `Summary`.
        public var location: String
        /// On the diff: the file, `RIGHT` (the head) or `LEFT` (removed lines), and its lines.
        /// Nil `path` puts the comment in the review's body.
        public var path: String?
        public var side: String?
        public var startLine: Int?
        public var line: Int?
        /// Why a line comment goes in the body instead, such as lines that aren't in the pull request's diff.
        public var note: String?
        public var id: String { commentID }
        public init(commentID: String, text: String, location: String, path: String? = nil, side: String? = nil, startLine: Int? = nil, line: Int? = nil, note: String? = nil) {
            self.commentID = commentID; self.text = text; self.location = location; self.path = path; self.side = side; self.startLine = startLine; self.line = line; self.note = note
        }
        /// `path` and its lines, as the confirmation shows them: `Sources/App.swift:12–14`.
        public var target: String? {
            guard let path, let line else { return nil }
            let lines = startLine.map { $0 == line ? "\(line)" : "\($0)–\(line)" } ?? "\(line)"
            return path + ":" + lines + (side == "LEFT" ? " (removed)" : "")
        }
    }

    /// `review.post`: posts the plan the reviewer confirmed. The host makes the plan again and
    /// refuses (`rejected`) when it differs, so nothing they didn't see goes out.
    public struct ReviewPostRequest: Codable, Sendable, Equatable {
        public var goalID: String; public var plan: ReviewPostPlan
        public init(goalID: String, plan: ReviewPostPlan) { self.goalID = goalID; self.plan = plan }
    }
    /// What `review.post` did: the comments marked posted and the review's link. `found` when an
    /// earlier try had already posted it (its marker was on the pull request), so nothing was sent again.
    public struct ReviewPostResult: Codable, Sendable, Equatable {
        public var posted: Int; public var url: String?; public var found: Bool
        public init(posted: Int, url: String?, found: Bool) { self.posted = posted; self.url = url; self.found = found }
    }

    /// `review.proofread`: asks the lead to check comments waiting to be posted and suggest
    /// corrections in their threads; it doesn't change them. `requested`.
    public struct ReviewProofreadRequest: Codable, Sendable, Equatable {
        public var goalID: String; public var guideID: String; public var commentIDs: [String]; public var requestID: String
        public init(goalID: String, guideID: String, commentIDs: [String], requestID: String) {
            self.goalID = goalID; self.guideID = guideID; self.commentIDs = commentIDs; self.requestID = requestID
        }
    }
}

extension HostClient {
    /// `review.postPlan`: reads the pull request through the host's `gh`, which can take a while.
    public func reviewPostPlan(_ query: HostAPI.ReviewPostQuery) async throws -> HostAPI.ReviewPostPlan {
        try await call(.reviewPostPlan, query, expecting: 1 << 20, timeout: 120)
    }
    /// `review.post`. Not queued: a post that didn't get through is the reviewer's to try again,
    /// and the host's marker check keeps that try from posting twice.
    public func reviewPost(_ request: HostAPI.ReviewPostRequest) async throws -> HostAPI.ReviewPostResult {
        try await call(.reviewPost, request, timeout: 180)
    }
}
