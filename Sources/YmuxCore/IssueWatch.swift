import Foundation

/// A wait on a GitHub repository's open issues that ymux polls itself (#279), as a
/// `pr_watch` does for one pull request (#257). The lead gives only data: the repository,
/// the trusted authors and filters. ymux runs one fixed, read-only GraphQL query through
/// `gh`, turns the open issues into lines (`IssueLines`) and compares them with
/// `LineWatch`, waking the lead only when an issue by a trusted author opens or, with
/// `comments`, when one of them comments on an open issue. Lines carry numbers, IDs and
/// logins, never titles or bodies: the lead reads those itself. An issue closing only
/// removes lines, which doesn't wake the lead (`LineWatch.absorbRemovals`).
public struct IssueWatch: Codable, Equatable, Sendable {
    public static let defaultInterval = 300
    public static let intervalRange = 60...86400

    /// `https://HOST/OWNER/REPO`, as ymux normalized it.
    public var repo: String
    /// Whose issues and comments count. Empty: the `gh` login's own, which is the user's.
    public var authors: [String]
    /// Only issues with any of these labels; empty for every issue.
    public var labels: [String]
    /// Comments by the authors on open issues count too, so a reply to a blocker wakes the lead.
    public var comments: Bool
    public var everySeconds: Int
    public var watch: LineWatch

    public var repository: GitRepository? { URL(string: repo).flatMap { Self.repository($0) } }
    /// Polls are shared by every check that watches the same repository's issues.
    public var key: String { repository.map(Self.key) ?? repo }
    static func key(_ r: GitRepository) -> String { "\(r.host)/\(r.owner)/\(r.name) issues" }
    /// What the lines depend on. A change needs `rearm`, so the baseline is never compared with lines made differently.
    public func sameSource(as other: IssueWatch) -> Bool {
        repo == other.repo && authors == other.authors && labels == other.labels && comments == other.comments
    }

    /// Reads `external_checks[].issue_watch`.
    public static func parse(_ value: Any?, now: Date) throws -> IssueWatch {
        guard let object = value as? Object else { throw YmuxError.message("issue_watch must be an object with a repo") }
        let unknown = Set(object.keys).subtracting(["repo", "authors", "labels", "comments", "every_seconds"])
        guard unknown.isEmpty else { throw YmuxError.message("issue_watch doesn't take " + unknown.sorted().joined(separator: ", ")) }
        guard let repo = validated(string(object["repo"]).trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw YmuxError.message("issue_watch repo must be a repository link, https://HOST/OWNER/REPO, or OWNER/REPO on github.com")
        }
        var authors: [String] = []
        if let value = object["authors"] {
            guard let list = value as? [String], list.count <= 20, list.allSatisfy(isLogin) else {
                throw YmuxError.message("issue_watch authors must be up to 20 GitHub logins")
            }
            authors = list
        }
        var labels: [String] = []
        if let value = object["labels"] {
            guard let list = value as? [String], list.count <= 20,
                  list.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0.count <= 100 && !$0.contains(where: \.isNewline) }) else {
                throw YmuxError.message("issue_watch labels must be up to 20 label names")
            }
            labels = list.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        var comments = true
        if let value = object["comments"] {
            guard let flag = value as? Bool else { throw YmuxError.message("issue_watch comments must be true or false") }
            comments = flag
        }
        var interval = defaultInterval
        if let value = object["every_seconds"] {
            guard let seconds = value as? Int, intervalRange.contains(seconds) else {
                throw YmuxError.message("issue_watch every_seconds must be a whole number from \(intervalRange.lowerBound) to \(intervalRange.upperBound)")
            }
            interval = seconds
        }
        return IssueWatch(repo: "https://\(repo.host)/\(repo.owner)/\(repo.name)", authors: authors, labels: labels, comments: comments,
                          everySeconds: interval, watch: LineWatch(armedAt: now))
    }

    /// `https://HOST/OWNER/REPO` (an issues or pulls page of it too), or `OWNER/REPO` on
    /// github.com. Only names GitHub allows reach `gh`: they go to it as query variables.
    static func validated(_ text: String) -> GitRepository? {
        if !text.contains("://") {
            let parts = text.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            return checked(GitRepository(host: "github.com", owner: String(parts[0]).lowercased(), name: String(parts[1]).lowercased()))
        }
        guard let url = URL(string: text), url.scheme?.lowercased() == "https", url.port == nil, url.user == nil else { return nil }
        return repository(url).flatMap(checked)
    }
    static func repository(_ url: URL) -> GitRepository? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 2 || (parts.count == 3 && ["issues", "pulls"].contains(parts[2])) else { return nil }
        return GitRepository(host: host, owner: parts[0].lowercased(), name: parts[1].lowercased())
    }
    private static func checked(_ r: GitRepository) -> GitRepository? {
        func only(_ value: String, _ allowed: String) -> Bool { !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || allowed.contains($0)) } }
        guard only(r.host, ".-"), !r.host.hasPrefix("-"), only(r.owner, "-_."), only(r.name, "-_."), !r.owner.hasPrefix("-"), !r.name.hasPrefix("-") else { return nil }
        return r
    }
    static func isLogin(_ text: String) -> Bool {
        (1...39).contains(text.count) && !text.hasPrefix("-") && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    var info: Object {
        var info: Object = ["repo": repo, "authors": authors.isEmpty ? "your gh login" as Any : authors, "labels": labels, "comments": comments, "every_seconds": everySeconds]
        switch watch.status {
        case .waitingForFirstPoll: info["status"] = "waiting_for_first_poll"
        case .unchanged: info["status"] = "unchanged"
        case .changed: info["status"] = watch.wake != nil ? "changed_update_queued" : "changed_settling"
        case .error(let error): info["status"] = "error"; info["last_error"] = error
        }
        info["last_poll_at"] = watch.lastPollAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull()
        info["baseline_at"] = watch.baselineAt.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull()
        return info
    }
}

/// A repository's open issues as the query returns them, before filters.
public struct IssueSnapshot: Equatable, Sendable {
    public struct Comment: Equatable, Sendable { public var id: Int; public var author: String? }
    public struct Issue: Equatable, Sendable {
        public var number: Int; public var author: String?; public var labels: [String]; public var comments: [Comment]
    }
    public var issues: [Issue] = []
}

/// The fixed, read-only queries. Only their variables change. `issues` lists issues
/// only, never pull requests.
enum IssueQuery {
    static let fields = "number author { login } labels(first: 50) { nodes { name } } comments(last: 100) { nodes { databaseId author { login } } }"
    static let first = "query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { issues(states: OPEN, first: 100, orderBy: {field: CREATED_AT, direction: ASC}) { pageInfo { hasNextPage endCursor } nodes { \(fields) } } } }"
    static let page = "query($owner: String!, $name: String!, $after: String!) { repository(owner: $owner, name: $name) { issues(states: OPEN, first: 100, after: $after, orderBy: {field: CREATED_AT, direction: ASC}) { pageInfo { hasNextPage endCursor } nodes { \(fields) } } } }"
    /// More open issues than this many pages is an error rather than an endless poll.
    static let pageLimit = 20

    /// Runs the query and follows every page. `run` takes `gh` arguments and returns its output.
    static func fetch(_ repo: GitRepository, run: ([String]) throws -> Data) throws -> IssueSnapshot {
        func connection(_ query: String, after: String?) throws -> Object {
            let strings = [("owner", repo.owner), ("name", repo.name)] + (after.map { [("after", $0)] } ?? [])
            let output = try run(PullRequestQuery.arguments(host: repo.host, query: query, strings: strings))
            guard let json = try? JSONSerialization.jsonObject(with: output) as? Object else { throw YmuxError.message("gh returned something other than JSON") }
            if let errors = json["errors"] as? [Object], !errors.isEmpty {
                throw YmuxError.message("GitHub: " + errors.prefix(3).map { string($0["message"]) }.joined(separator: "; "))
            }
            guard let repository = object(json["data"])["repository"] as? Object else {
                throw YmuxError.message("GitHub has no repository \(repo.owner)/\(repo.name) on \(repo.host), or this gh login can't read it")
            }
            return object(repository["issues"])
        }
        var page = try connection(first, after: nil), nodes = page["nodes"] as? [Object] ?? [], pages = 1
        while object(page["pageInfo"])["hasNextPage"] as? Bool == true {
            let cursor = string(object(page["pageInfo"])["endCursor"])
            guard !cursor.isEmpty else { throw YmuxError.message("GitHub returned a page without a cursor") }
            pages += 1
            guard pages <= pageLimit else { throw YmuxError.message("The repository has more than \(pageLimit * 100) open issues") }
            page = try connection(Self.page, after: cursor)
            nodes += page["nodes"] as? [Object] ?? []
        }
        return IssueSnapshot(issues: nodes.compactMap { node in
            guard let number = node["number"] as? Int else { return nil }
            let labels = (object(node["labels"])["nodes"] as? [Object] ?? []).map { string($0["name"]) }
            let comments = (object(node["comments"])["nodes"] as? [Object] ?? []).compactMap { c -> IssueSnapshot.Comment? in
                guard let id = c["databaseId"] as? Int else { return nil }
                return .init(id: id, author: object(c["author"])["login"] as? String)
            }
            return .init(number: number, author: object(node["author"])["login"] as? String, labels: labels, comments: comments)
        })
    }
}

public enum IssueLines {
    /// One line per open issue by a trusted author (with any of `labels`), and with
    /// `comments` one per comment a trusted author wrote on it, in issue and comment order.
    public static func lines(_ s: IssueSnapshot, repo: GitRepository, authors: [String], labels: [String], comments: Bool) -> [String] {
        let trusted = Set(authors.map { $0.lowercased() }), wanted = Set(labels.map { $0.lowercased() })
        func trusts(_ login: String?) -> Bool { login.map { trusted.contains($0.lowercased()) } ?? false }
        var lines = ["repo \(repo.host)/\(repo.owner)/\(repo.name)"]
        for issue in s.issues.sorted(by: { $0.number < $1.number }) where trusts(issue.author) {
            guard wanted.isEmpty || issue.labels.contains(where: { wanted.contains($0.lowercased()) }) else { continue }
            lines.append("issue #\(issue.number) open by " + PullRequestLines.word(issue.author ?? "ghost"))
            if comments {
                lines += issue.comments.filter { trusts($0.author) }.sorted { $0.id < $1.id }
                    .map { "issue #\(issue.number) comment \($0.id) by " + PullRequestLines.word($0.author ?? "ghost") }
            }
        }
        return lines
    }
}

extension GitHubCLI {
    /// One poll of a repository's open issues: the login (unless already known) and the issues.
    static func pollIssues(_ repo: GitRepository, executable: String?, knownLogin: String?) throws -> (snapshot: IssueSnapshot, login: String) {
        guard let executable else { throw YmuxError.message("gh isn't installed in /opt/homebrew/bin, /usr/local/bin, /usr/bin or /bin") }
        let login = try knownLogin ?? self.login(executable, host: repo.host)
        let snapshot = try IssueQuery.fetch(repo) { try run(executable, $0) }
        return (snapshot, login)
    }
}

/// The watch ymux polls for a check, of any kind, as the goal page shows it.
public struct PolledWatch: Equatable {
    public enum Kind: Equatable { case pullRequest, issues, script }
    public let kind: Kind
    /// The poll's key: `HOST/OWNER/REPO#N`, `HOST/OWNER/REPO issues` or `ID@VERSION#ARGS`.
    public let key: String
    /// The pull request or issues page; empty for a script trigger.
    public let url: String
    public let watch: LineWatch
    /// The trigger: `github.pr`, `github.issues` or a script trigger's ID.
    public var trigger: String = ""
    /// What the panel calls it: the pull request or repository, or the trigger with its args.
    public var label: String = ""
}

extension GoalCheck {
    public var polledWatch: PolledWatch? {
        if let prWatch { return PolledWatch(kind: .pullRequest, key: prWatch.key, url: prWatch.url, watch: prWatch.watch, trigger: BuiltinTriggers.pullRequestID, label: prWatch.key) }
        if let issueWatch { return PolledWatch(kind: .issues, key: issueWatch.key, url: issueWatch.repo + "/issues", watch: issueWatch.watch, trigger: BuiltinTriggers.issuesID, label: issueWatch.key) }
        // A script trigger's wait polls once a version of it has been approved for it.
        if let wait = scriptTrigger, let version = wait.version {
            return PolledWatch(kind: .script, key: wait.key(version: version), url: "", watch: wait.watch, trigger: wait.name, label: wait.name + (wait.args.isEmpty ? "" : " · " + wait.args.summary))
        }
        return nil
    }
}
