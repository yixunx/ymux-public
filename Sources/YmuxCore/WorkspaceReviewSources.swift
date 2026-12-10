import Foundation

/// What the Review tab reads from the checkout behind a guide (#188): its git source and
/// the pictures its steps show. The local host reads its own disk; a remote host
/// (`RemoteHost`) reads them through the host API (`review.source`, `review.media`), so the
/// page stays the same for both.
@MainActor public protocol WorkspaceReviewSources: AnyObject {
    /// `ReviewSource.load` for the host's checkout. Never throws: what went wrong is the
    /// source's `error` (or a note), which the page shows. Reads in two phases (#291): when the
    /// working-tree scan takes a while, `partial` gets the commit side (`workingTreePending`)
    /// first. The finished source is kept for `cachedReviewSource`.
    func loadReviewSource(_ guide: ReviewGuide, version: Int?, load: Set<String>, expanded: Set<String>, commits: Set<String>,
                          partial: @escaping @MainActor @Sendable (ReviewSource) -> Void) async -> ReviewSource
    /// The source last read for a guide version (nil: the latest), to show at once while the
    /// tab reads the checkout again (#291).
    func cachedReviewSource(_ guide: ReviewGuide, version: Int?) -> ReviewSource?
    /// A stored picture or video of a goal's guide (`ReviewMedia`, by its content name) on
    /// this Mac's disk: in `reviewMediaFolder`, fetched there first for a remote host. Nil
    /// when there's none.
    func reviewMediaFile(goalID: String, name: String) async -> URL?
    /// Whether this host supports inferring a PR link for a guide's own checkout.
    var supportsReviewPullRequest: Bool { get }
    /// The display-only link for the guide's checkout. Throws if the lookup fails.
    func inferredReviewPullRequest(_ guide: ReviewGuide) async throws -> ReviewPullRequest?
    /// Whether `loadReviewSource` can read the checkout now (a remote host is connected);
    /// the page reads it again when this turns true.
    var canReadReviewSource: Bool { get }
    /// Why this host has no guided review, for the Review tab's empty state: a remote
    /// host whose ymuxd is older than review. Nil when it has it.
    var reviewUnavailableNote: String? { get }
}

extension WorkspaceReviewSources {
    /// The finished source only, without showing the commit side first.
    public func loadReviewSource(_ guide: ReviewGuide, version: Int?, load: Set<String>, expanded: Set<String>, commits: Set<String>) async -> ReviewSource {
        await loadReviewSource(guide, version: version, load: load, expanded: expanded, commits: commits, partial: { _ in })
    }
}

extension Coordinator: WorkspaceReviewSources {
    public func loadReviewSource(_ guide: ReviewGuide, version: Int?, load: Set<String>, expanded: Set<String>, commits: Set<String>,
                                 partial: @escaping @MainActor @Sendable (ReviewSource) -> Void) async -> ReviewSource {
        let ticket = reviewSources.begin()
        let source = await ReviewSource.phased(first: {
            await Task.detached(priority: .userInitiated) {
                var source = ReviewSource.read(guide, version: version, load: load, commits: commits, workingTree: false)
                source.highlight(guide, expanded: expanded)
                return source
            }.value
        }, second: { commitSide in
            await Task.detached(priority: .userInitiated) {
                var source = commitSide
                source.readWorkingTree()
                source.highlightUncommitted(expanded: expanded)
                return source
            }.value
        }, partial: { await partial($0) })
        if reviewGuide(guide.id) != nil { reviewSources.store(source, ticket: ticket) }
        return source
    }
    public func cachedReviewSource(_ guide: ReviewGuide, version: Int?) -> ReviewSource? {
        guard let number = guide.version(version)?.number else { return nil }
        return reviewSources.source(guideID: guide.id, version: number)
    }
    public var supportsReviewPullRequest: Bool { true }
    public func inferredReviewPullRequest(_ guide: ReviewGuide) async throws -> ReviewPullRequest? {
        let worktree = guide.worktree
        return try await Task.detached { try GitWorktree.pullRequest(forCheckout: worktree) }.value
    }
    public var canReadReviewSource: Bool { true }
    public var reviewUnavailableNote: String? { nil }
    public func reviewMediaFile(goalID: String, name: String) async -> URL? {
        guard ReviewMedia.isName(name), let file = reviewMediaFolder(goalID)?.appendingPathComponent(name), FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }
}
