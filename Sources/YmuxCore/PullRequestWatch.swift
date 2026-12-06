import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A wait on a GitHub pull request that ymux polls itself (#257). The lead gives
/// only data, the PR's URL and filters; ymux runs one fixed, read-only GraphQL
/// query through `gh`, turns the result into lines (`PullRequestLines`) and
/// compares them with `LineWatch`, waking the lead only when they change.
public struct PullRequestWatch: Codable, Equatable, Sendable {
    public static let kinds = ["state", "review", "comment", "resolve", "push", "ci"]
    /// CI changes state on every run, so it wakes the lead only when asked for.
    public static let defaultKinds = ["state", "review", "comment", "resolve", "push"]
    public static let defaultInterval = 120
    public static let intervalRange = 60...86400

    /// `https://HOST/OWNER/REPO/pull/NUMBER`, as ymux normalized it.
    public var url: String
    public var wakeOn: [String]
    public var ignoreAuthors: [String]
    public var ignoreBots: Bool
    public var everySeconds: Int
    public var watch: LineWatch

    public var pullRequest: PullRequest? { URL(string: url).flatMap(PullRequest.init) }
    /// Polls are shared by every check that watches the same pull request.
    public var key: String { pullRequest.map(Self.key) ?? url }
    static func key(_ pr: PullRequest) -> String { "\(pr.repository.host)/\(pr.repository.owner)/\(pr.repository.name)#\(pr.number)" }
    /// What the lines depend on. A change needs `rearm`, so the baseline is never compared with lines made differently.
    public func sameSource(as other: PullRequestWatch) -> Bool {
        url == other.url && wakeOn == other.wakeOn && ignoreAuthors == other.ignoreAuthors && ignoreBots == other.ignoreBots
    }

    /// Reads `external_checks[].pr_watch`.
    public static func parse(_ value: Any?, now: Date) throws -> PullRequestWatch {
        guard let object = value as? Object else { throw YmuxError.message("pr_watch must be an object with a url") }
        let unknown = Set(object.keys).subtracting(["url", "wake_on", "ignore_authors", "ignore_bots", "every_seconds"])
        guard unknown.isEmpty else { throw YmuxError.message("pr_watch doesn't take " + unknown.sorted().joined(separator: ", ")) }
        let text = string(object["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pr = validated(text) else {
            throw YmuxError.message("pr_watch url must be a pull request link, https://HOST/OWNER/REPO/pull/NUMBER")
        }
        var kinds = defaultKinds
        if let value = object["wake_on"] {
            guard let list = value as? [String], !list.isEmpty, list.allSatisfy(Self.kinds.contains(_:)) else {
                throw YmuxError.message("pr_watch wake_on must be a non-empty list of " + Self.kinds.joined(separator: ", "))
            }
            kinds = Self.kinds.filter(list.contains)
        }
        var authors: [String] = []
        if let value = object["ignore_authors"] {
            guard let list = value as? [String], list.count <= 50,
                  list.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0.count <= 100 && !$0.contains(where: \.isNewline) }) else {
                throw YmuxError.message("pr_watch ignore_authors must be up to 50 logins or shell-style patterns such as svc-*")
            }
            authors = list.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        var bots = false
        if let value = object["ignore_bots"] {
            guard let flag = value as? Bool else { throw YmuxError.message("pr_watch ignore_bots must be true or false") }
            bots = flag
        }
        var interval = defaultInterval
        if let value = object["every_seconds"] {
            guard let seconds = value as? Int, intervalRange.contains(seconds) else {
                throw YmuxError.message("pr_watch every_seconds must be a whole number from \(intervalRange.lowerBound) to \(intervalRange.upperBound)")
            }
            interval = seconds
        }
        return PullRequestWatch(url: canonicalURL(pr), wakeOn: kinds, ignoreAuthors: authors, ignoreBots: bots, everySeconds: interval, watch: LineWatch(armedAt: now))
    }

    /// Only names GitHub allows reach `gh`: they go to it as query variables, never as part of the query.
    static func validated(_ text: String) -> PullRequest? {
        guard let url = URL(string: text), url.scheme?.lowercased() == "https", url.port == nil, url.user == nil,
              let pr = PullRequest(url) else { return nil }
        let host = pr.repository.host, owner = pr.repository.owner, name = pr.repository.name
        func only(_ value: String, _ allowed: String) -> Bool { !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || allowed.contains($0)) } }
        guard only(host, ".-"), !host.hasPrefix("-"), only(owner, "-_."), only(name, "-_."), !owner.hasPrefix("-"), !name.hasPrefix("-"), pr.number <= Int(Int32.max) else { return nil }
        return pr
    }
    static func canonicalURL(_ pr: PullRequest) -> String {
        "https://\(pr.repository.host)/\(pr.repository.owner)/\(pr.repository.name)/pull/\(pr.number)"
    }

    var info: Object {
        var info: Object = ["url": url, "wake_on": wakeOn, "ignore_authors": ignoreAuthors, "ignore_bots": ignoreBots, "every_seconds": everySeconds]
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

/// The pull request as the query returns it, before filters.
public struct PullRequestSnapshot: Equatable, Sendable {
    public struct Author: Equatable, Sendable { public var login: String; public var bot: Bool }
    public struct Review: Equatable, Sendable { public var id: Int; public var author: Author?; public var state: String; public var url: String }
    public struct Comment: Equatable, Sendable { public var id: Int; public var author: Author?; public var url: String; public var replyTo: Int?; public var pending: Bool }
    public struct Thread: Equatable, Sendable { public var resolved: Bool; public var resolvedBy: Author?; public var comments: [Comment] }
    public struct Commit: Equatable, Sendable { public var oid: String; public var name: String?; public var login: String?; public var ci: String? }
    public var state = ""
    public var draft = false
    public var reviewDecision: String?
    public var commits: [Commit] = []
    public var reviews: [Review] = []
    public var comments: [Comment] = []
    public var threads: [Thread] = []
}

/// The fixed, read-only queries. Only their variables change.
enum PullRequestQuery {
    static let reviewFields = "databaseId state url author { login __typename }"
    static let commentFields = "databaseId url author { login __typename }"
    static let threadCommentFields = "databaseId state url replyTo { databaseId } author { login __typename }"
    static let threadFields = "id isResolved resolvedBy { login __typename } comments(first: 100) { pageInfo { hasNextPage endCursor } nodes { \(threadCommentFields) } }"
    static let main = """
    query($owner: String!, $name: String!, $number: Int!) {
      repository(owner: $owner, name: $name) {
        pullRequest(number: $number) {
          state isDraft reviewDecision
          commits(last: 100) { nodes { commit { oid author { name user { login } } statusCheckRollup { state } } } }
          reviews(first: 100) { pageInfo { hasNextPage endCursor } nodes { \(reviewFields) } }
          comments(first: 100) { pageInfo { hasNextPage endCursor } nodes { \(commentFields) } }
          reviewThreads(first: 100) { pageInfo { hasNextPage endCursor } nodes { \(threadFields) } }
        }
      }
    }
    """
    static func page(_ connection: String, _ fields: String) -> String {
        "query($owner: String!, $name: String!, $number: Int!, $after: String!) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { \(connection)(first: 100, after: $after) { pageInfo { hasNextPage endCursor } nodes { \(fields) } } } } }"
    }
    static let reviews = page("reviews", reviewFields)
    static let comments = page("comments", commentFields)
    static let threads = page("reviewThreads", threadFields)
    static let threadComments = "query($id: ID!, $after: String!) { node(id: $id) { ... on PullRequestReviewThread { comments(first: 100, after: $after) { pageInfo { hasNextPage endCursor } nodes { \(threadCommentFields) } } } } }"
    static let all = [main, reviews, comments, threads, threadComments]
    /// A connection longer than this many pages is an error rather than an endless poll.
    static let pageLimit = 50

    /// `gh api graphql` arguments. Strings go as `-f` (never read as `@file`); the number is checked digits.
    static func arguments(host: String, query: String, strings: [(String, String)], number: Int? = nil) -> [String] {
        var args = ["api", "graphql", "--hostname", host, "-f", "query=" + query]
        for (name, value) in strings { args += ["-f", name + "=" + value] }
        if let number { args += ["-F", "number=\(number)"] }
        return args
    }

    /// Runs the query and follows every page. `run` takes `gh` arguments and returns its output.
    static func fetch(_ pr: PullRequest, run: ([String]) throws -> Data) throws -> PullRequestSnapshot {
        let host = pr.repository.host
        let repo = [("owner", pr.repository.owner), ("name", pr.repository.name)]
        func data(_ query: String, _ extra: [(String, String)], number: Bool = true) throws -> Object {
            let output = try run(arguments(host: host, query: query, strings: (number ? repo : []) + extra, number: number ? pr.number : nil))
            guard let json = try? JSONSerialization.jsonObject(with: output) as? Object else { throw YmuxError.message("gh returned something other than JSON") }
            if let errors = json["errors"] as? [Object], !errors.isEmpty {
                throw YmuxError.message("GitHub: " + errors.prefix(3).map { string($0["message"]) }.joined(separator: "; "))
            }
            return object(json["data"])
        }
        func pullRequest(_ data: Object) throws -> Object {
            guard let value = object(data["repository"])["pullRequest"] as? Object else {
                throw YmuxError.message("GitHub has no pull request \(pr.repository.owner)/\(pr.repository.name)#\(pr.number) on \(host), or this gh login can't read it")
            }
            return value
        }
        /// Nodes of a connection, following `after` from its first page.
        func all(_ first: Object, next: (String) throws -> Object) throws -> [Object] {
            var nodes = first["nodes"] as? [Object] ?? [], info = object(first["pageInfo"]), pages = 1
            while info["hasNextPage"] as? Bool == true {
                let cursor = string(info["endCursor"])
                guard !cursor.isEmpty else { throw YmuxError.message("GitHub returned a page without a cursor") }
                pages += 1
                guard pages <= pageLimit else { throw YmuxError.message("The pull request has more than \(pageLimit * 100) items in one list") }
                let connection = try next(cursor)
                nodes += connection["nodes"] as? [Object] ?? []; info = object(connection["pageInfo"])
            }
            return nodes
        }
        let main = try pullRequest(try data(Self.main, []))
        var snapshot = PullRequestSnapshot()
        snapshot.state = string(main["state"]); snapshot.draft = main["isDraft"] as? Bool ?? false
        snapshot.reviewDecision = main["reviewDecision"] as? String
        snapshot.commits = (object(main["commits"])["nodes"] as? [Object] ?? []).map { node in
            let commit = object(node["commit"]), author = object(commit["author"])
            return .init(oid: string(commit["oid"]), name: author["name"] as? String, login: object(author["user"])["login"] as? String,
                         ci: object(commit["statusCheckRollup"])["state"] as? String)
        }
        snapshot.reviews = try all(object(main["reviews"])) { after in object(try pullRequest(try data(reviews, [("after", after)]))["reviews"]) }.compactMap { node in
            guard let id = node["databaseId"] as? Int else { return nil }
            return .init(id: id, author: author(node["author"]), state: string(node["state"]), url: string(node["url"]))
        }
        snapshot.comments = try all(object(main["comments"])) { after in object(try pullRequest(try data(comments, [("after", after)]))["comments"]) }.compactMap(comment)
        snapshot.threads = try all(object(main["reviewThreads"])) { after in object(try pullRequest(try data(threads, [("after", after)]))["reviewThreads"]) }.map { node in
            let id = string(node["id"])
            let nodes = try all(object(node["comments"])) { after in
                guard !id.isEmpty else { throw YmuxError.message("GitHub returned a review thread without an ID") }
                return object(object(try data(threadComments, [("id", id), ("after", after)], number: false)["node"])["comments"])
            }
            return .init(resolved: node["isResolved"] as? Bool ?? false, resolvedBy: author(node["resolvedBy"]), comments: nodes.compactMap(comment))
        }
        return snapshot
    }
    static func author(_ value: Any?) -> PullRequestSnapshot.Author? {
        guard let author = value as? Object, let login = author["login"] as? String, !login.isEmpty else { return nil }
        return .init(login: login, bot: string(author["__typename"]) == "Bot")
    }
    static func comment(_ node: Object) -> PullRequestSnapshot.Comment? {
        guard let id = node["databaseId"] as? Int else { return nil }
        return .init(id: id, author: author(node["author"]), url: string(node["url"]), replyTo: object(node["replyTo"])["databaseId"] as? Int,
                     pending: string(node["state"]) == "PENDING")
    }
}

/// Turns a snapshot into the lines a watch compares (#257): one fact per line, in a
/// stable order, with IDs, logins and URLs but no text other people wrote.
public enum PullRequestLines {
    public struct Filters: Equatable, Sendable {
        public var wakeOn: Set<String>
        public var ignoreAuthors: [String]
        public var ignoreBots: Bool
        /// The `gh` login's own activity is ignored: agents push and comment as the user.
        public var ownLogin: String?
        public init(wakeOn: Set<String>, ignoreAuthors: [String], ignoreBots: Bool, ownLogin: String?) {
            self.wakeOn = wakeOn; self.ignoreAuthors = ignoreAuthors; self.ignoreBots = ignoreBots; self.ownLogin = ownLogin
        }
        init(_ watch: PullRequestWatch, ownLogin: String?) {
            self.init(wakeOn: Set(watch.wakeOn), ignoreAuthors: watch.ignoreAuthors, ignoreBots: watch.ignoreBots, ownLogin: ownLogin)
        }
        /// A deleted account shows as `ghost`.
        func keeps(login: String, bot: Bool) -> Bool {
            if ignoreBots && bot { return false }
            if let ownLogin, login.caseInsensitiveCompare(ownLogin) == .orderedSame { return false }
            return !ignoreAuthors.contains { fnmatch($0, login, FNM_CASEFOLD) == 0 }
        }
        func keeps(_ author: PullRequestSnapshot.Author?) -> Bool { keeps(login: author?.login ?? "ghost", bot: author?.bot ?? false) }
        /// A commit author without a GitHub account is matched by name; a name like `x[bot]` counts as a bot.
        func keeps(_ commit: PullRequestSnapshot.Commit) -> Bool {
            let who = commit.login ?? commit.name ?? ""
            return keeps(login: who, bot: who.hasSuffix("[bot]"))
        }
    }

    public static func lines(_ s: PullRequestSnapshot, pr: PullRequest, filters f: Filters) -> [String] {
        var lines = ["pr \(PullRequestWatch.key(pr))"]
        if f.wakeOn.contains("state") { lines += ["state " + word(s.state), "draft \(s.draft)"] }
        if f.wakeOn.contains("review") {
            lines.append("review_decision " + word(s.reviewDecision ?? "NONE"))
            lines += s.reviews.filter { $0.state != "PENDING" && f.keeps($0.author) }.sorted { $0.id < $1.id }
                .map { "review \($0.id) \(login($0.author)) \(word($0.state)) \(word($0.url))" }
        }
        if f.wakeOn.contains("comment") {
            let thread = s.threads.flatMap(\.comments).filter { !$0.pending && f.keeps($0.author) }
                .map { ($0.id, "comment \($0.id) \(login($0.author)) thread" + ($0.replyTo.map { " reply_to=\($0)" } ?? "") + " " + word($0.url)) }
            let issue = s.comments.filter { f.keeps($0.author) }.map { ($0.id, "comment \($0.id) \(login($0.author)) issue \(word($0.url))") }
            lines += (thread + issue).sorted { $0.0 < $1.0 }.map(\.1)
        }
        if f.wakeOn.contains("resolve") {
            lines += s.threads.compactMap { thread -> (Int, String)? in
                guard thread.resolved, let by = thread.resolvedBy, f.keeps(by), let first = thread.comments.first else { return nil }
                return (first.id, "resolved \(first.id) \(login(by))")
            }.sorted { $0.0 < $1.0 }.map(\.1)
        }
        if f.wakeOn.contains("push"), let commit = s.commits.last(where: f.keeps) {
            lines.append("push \(commit.oid.prefix(7)) " + word(commit.login ?? commit.name ?? "unknown"))
        }
        if f.wakeOn.contains("ci") {
            let ci: String
            switch s.commits.last?.ci {
            case "SUCCESS": ci = "success"
            case "FAILURE": ci = "failure"
            case "ERROR": ci = "error"
            case "PENDING", "EXPECTED": ci = "pending"
            case nil: ci = "none"
            case let other?: ci = word(other.lowercased())
            }
            lines.append("ci " + ci)
        }
        return lines
    }
    static func login(_ author: PullRequestSnapshot.Author?) -> String { word(author?.login ?? "ghost") }
    /// One field of a line: no line breaks or control characters, and bounded.
    static func word(_ text: String) -> String {
        let cleaned = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : Character($0) })
        return String(cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(300))
    }
}

/// Runs `gh` with a fixed environment and a deadline (#257). Without `HOME` it can't
/// find its login; nothing else from ymux's own environment is passed on.
enum GitHubCLI {
    static let path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    static let timeout: TimeInterval = 60
    static let outputLimit = 32 * 1024 * 1024

    static func environment() -> [String: String] {
        var home = NSHomeDirectory(), user = NSUserName()
        if let entry = getpwuid(getuid()) {
            if let dir = entry.pointee.pw_dir { home = String(cString: dir) }
            if let name = entry.pointee.pw_name { user = String(cString: name) }
        }
        return ["HOME": home, "USER": user, "LANG": "en_US.UTF-8", "PATH": path]
    }
    static func executable(override: String? = nil) -> String? {
        if let override { return override }
        return path.split(separator: ":").map { $0 + "/gh" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = timeout) throws -> Data {
        let result = try ReviewProcess.run(executable, arguments, environment: environment(), timeout: timeout, outputLimit: outputLimit)
        if result.timedOut { throw YmuxError.message("gh didn't finish within \(Int(timeout)) seconds and was stopped") }
        if result.tooLarge { throw YmuxError.message("gh returned more than \(outputLimit / 1024 / 1024) MB") }
        guard result.status == 0 else {
            let text = String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // A GraphQL error comes back as JSON on stdout too; its message is more useful.
            if let json = try? JSONSerialization.jsonObject(with: result.output) as? Object, let errors = json["errors"] as? [Object], !errors.isEmpty {
                throw YmuxError.message("GitHub: " + errors.prefix(3).map { string($0["message"]) }.joined(separator: "; "))
            }
            throw YmuxError.message(text.isEmpty ? "gh exited with status \(result.status)" : "gh: " + String(text.prefix(500)))
        }
        return result.output
    }
    /// The login `gh` uses on `host`.
    static func login(_ executable: String, host: String) throws -> String {
        let output = try run(executable, ["api", "user", "--hostname", host, "--jq", ".login"])
        let login = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty, !login.contains(where: \.isWhitespace) else { throw YmuxError.message("gh api user returned no login for \(host)") }
        return login
    }
    /// One poll: the login (unless already known) and the pull request.
    static func poll(_ pr: PullRequest, executable: String?, knownLogin: String?) throws -> (snapshot: PullRequestSnapshot, login: String) {
        guard let executable else { throw YmuxError.message("gh isn't installed in /opt/homebrew/bin, /usr/local/bin, /usr/bin or /bin") }
        let login = try knownLogin ?? self.login(executable, host: pr.repository.host)
        let snapshot = try PullRequestQuery.fetch(pr) { try run(executable, $0) }
        return (snapshot, login)
    }
}
