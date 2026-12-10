import Foundation

/// The PR description is a snapshot from the goal's host, separate from the
/// guide's pullRequest, which controls how a checkout of someone else's PR is used.
enum ReviewPullRequestDescription {
    static let title = "PR description"
    static let discoveryTimeout: TimeInterval = 15
    static let apiTimeout: TimeInterval = 10

    case open(ReviewPullRequest, body: String)
    case noPullRequest
    case closed
    case unavailable

    var hasBody: Bool {
        if case .open(_, let body) = self { return body.contains { !$0.isWhitespace } }
        return false
    }

    /// Run off the main actor. Discovery and the API call each have a
    /// timeout, and neither is required to review the checkout.
    static func read(checkout: String, known: ReviewPullRequest?, run: GitHubRun) -> Self {
        do {
            guard let pr = try known ?? GitWorktree.pullRequest(forCheckout: checkout, timeout: discoveryTimeout) else { return .noPullRequest }
            let (path, host) = try ReviewPosting.apiPath(pr)
            let output = try run(["api", path, "--hostname", host], nil)
            let result = try JSONDecoder().decode(Payload.self, from: output)
            switch result.state {
            case "open": return .open(pr, body: result.body ?? "")
            case "closed": return .closed
            default: return .unavailable
            }
        } catch { return .unavailable }
    }

    private struct Payload: Decodable {
        var state: String
        var body: String?
    }

    /// Only a continued content step with the old canonical title and no
    /// explicit rewrite is eligible for migration from a hand-written guide.
    static func continuesLegacyStep(_ input: ReviewStepInput, _ previous: ReviewStep?) -> Bool {
        previous?.isLegacyPRDescription == true && input.title == nil && input.explanation == nil && input.units.isEmpty && input.context.isEmpty
    }

    func text(previous: ReviewStep?) -> (text: String, warning: String?) {
        switch self {
        case .open(_, let body):
            return (hasBody ? body : "This pull request has no description.", nil)
        case .noPullRequest:
            return fallback(previous, reason: "No pull request was found for this checkout. Push the branch and open a PR, then save a revision, or omit the step.")
        case .closed:
            return fallback(previous, reason: "The pull request is closed. Omit the step if it is no longer relevant.")
        case .unavailable:
            return fallback(previous, reason: "Couldn't read the pull request description. Check Git access, the gh installation and gh auth status on the goal's host, then save a revision, or supply a manual content step.")
        }
    }

    private func fallback(_ previous: ReviewStep?, reason: String) -> (text: String, warning: String?) {
        if let previous { return (previous.explanation, reason + " Kept the previous version's text.") }
        return ("The pull request description is unavailable.", reason)
    }
}
