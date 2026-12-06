import Foundation

/// A GitHub or GitHub Enterprise pull request link: `https://HOST/OWNER/REPO/pull/NUMBER[/…]` (#171).
public struct PullRequest: Equatable, Hashable, Sendable {
    public var repository: GitRepository
    public var number: Int
    public init?(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[2] == "pull", let number = Int(parts[3]), number > 0 else { return nil }
        repository = GitRepository(host: host, owner: parts[0].lowercased(), name: parts[1].lowercased())
        self.number = number
    }
}

/// Where a repository lives, as read from a pull request link or a git remote URL.
public struct GitRepository: Equatable, Hashable, Sendable {
    public var host: String
    public var owner: String
    public var name: String
    /// Reads `https://HOST/OWNER/REPO(.git)`, `ssh://git@HOST[:PORT]/OWNER/REPO(.git)`
    /// and scp-style `git@HOST:OWNER/REPO(.git)` remote URLs.
    public init?(remote: String) {
        let text = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        var host: String, path: String
        if text.contains("://") {
            guard let parts = URLComponents(string: text), let name = parts.host, !name.isEmpty else { return nil }
            host = name; path = parts.path
        } else if let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/") {
            host = String(text[..<colon]); path = String(text[text.index(after: colon)...])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        } else { return nil }
        let components = path.split(separator: "/").map(String.init)
        guard components.count == 2, !host.isEmpty else { return nil }
        var repo = components[1]
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        guard !repo.isEmpty else { return nil }
        self.init(host: host.lowercased(), owner: components[0].lowercased(), name: repo.lowercased())
    }
    public init(host: String, owner: String, name: String) { self.host = host; self.owner = owner; self.name = name }
    /// The `hostname` line of `ssh -G HOST`, which resolves a `Host` alias.
    static func sshHostName(config: String) -> String? {
        config.split(separator: "\n").first { $0.hasPrefix("hostname ") }.map { $0.dropFirst(9).trimmingCharacters(in: .whitespaces).lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
    }
    /// Whether a remote can be this repository: same owner and name, and the
    /// same host unless the remote names an ssh host alias (`work:owner/repo`).
    func accepts(remote other: GitRepository, ssh: Bool) -> Bool {
        owner == other.owner && name == other.name && (host == other.host || ssh)
    }
}

extension GitWorktree {
    /// Pairs worktrees with the pull requests made from them (#171): a pull request
    /// matches when its head commit (`refs/pull/N/head`, read with `git ls-remote`
    /// from a remote of the same repository) is the worktree's checked-out commit
    /// or its branch's upstream. Returns worktree path → pull request URLs.
    /// Runs git, including network calls, so call it off the main thread.
    public static func pullRequestLinks(worktrees: [String], pullRequests: [(url: String, pullRequest: PullRequest)]) -> [String: [String]] {
        let trees = worktrees.filter(isLinked).compactMap { WorktreeHeads.read($0) }
        var links: [String: [String]] = [:]
        for item in pullRequests {
            let candidates = trees.compactMap { tree in tree.remote(for: item.pullRequest.repository).map { (tree, $0) } }
            guard let (first, remote) = candidates.first,
                  let output = try? run(["-C", first.path, "ls-remote", remote, "refs/pull/\(item.pullRequest.number)/head"], timeout: 15),
                  let head = output.split(separator: "\t").first.map(String.init), head.count >= 40 else { continue }
            for (tree, _) in candidates where tree.commits.contains(head) { links[tree.path, default: []].append(item.url) }
        }
        return links
    }
    /// The pull request a checkout's work is in (#236): the newest one in any of its
    /// remotes whose head (`refs/pull/N/head`, read with `git ls-remote`) is the
    /// checked-out commit, its branch's upstream, or that branch on a remote. Works
    /// with GitHub and GitHub Enterprise through your git credentials. Nil when there
    /// is none; throws when no remote could be asked, so a known pull request isn't
    /// forgotten while offline. Runs git over the network, so call it off the main thread.
    public static func pullRequest(forCheckout path: String) throws -> ReviewPullRequest? {
        try pullRequest(forCheckout: path, timeout: nil)
    }

    /// A host request can set a single deadline across the checkout, remotes and ssh lookup.
    static func pullRequest(forCheckout path: String, timeout: TimeInterval?) throws -> ReviewPullRequest? {
        let deadline = timeout.map { ProcessInfo.processInfo.systemUptime + $0 }
        func checkDeadline() throws {
            if let deadline, ProcessInfo.processInfo.systemUptime >= deadline {
                throw YmuxError.message("Pull request lookup timed out")
            }
        }
        let checkout = WorktreeHeads.read(path, deadline: deadline)
        try checkDeadline()
        guard var tree = checkout else { return nil }
        let remotes = tree.remotes.filter { !$0.name.hasPrefix("-") && GitRepository(remote: $0.url) != nil }
        var pulls: [(number: Int, head: String, url: String)] = [], answered = false
        for remote in remotes {
            let output = try? run(["-C", path, "ls-remote", remote.name, "refs/pull/*/head"] + (tree.branch.map { ["refs/heads/" + $0] } ?? []), timeout: 30, deadline: deadline)
            try checkDeadline()
            guard let output else { continue }
            answered = true
            for line in output.split(separator: "\n") {
                let parts = line.split(separator: "\t").map(String.init)
                guard parts.count == 2, parts[0].count >= 40 else { continue }
                if parts[1].hasPrefix("refs/heads/") { tree.commits.insert(parts[0]); continue }
                let ref = parts[1].split(separator: "/")
                if ref.count == 4, let number = Int(ref[2]), number > 0 { pulls.append((number, parts[0], remote.url)) }
            }
        }
        guard answered || remotes.isEmpty else { throw YmuxError.message("No remote of \(path) answered") }
        guard let pull = pulls.filter({ tree.commits.contains($0.head) }).max(by: { $0.number < $1.number }),
              let repository = GitRepository(remote: pull.url) else { return nil }
        let scheme = pull.url.lowercased().hasPrefix("http://") ? "http" : "https"
        let host = webHost(repository.host, remote: pull.url, deadline: deadline)
        try checkDeadline()
        return ReviewPullRequest(url: "\(scheme)://\(host)/\(repository.owner)/\(repository.name)/pull/\(pull.number)", number: pull.number)
    }
    /// The host serving a remote's web pages. An ssh remote can name a `Host` alias
    /// from your ssh configuration (`work:owner/repo`), and GitHub also takes ssh at
    /// ssh.github.com.
    private static func webHost(_ host: String, remote: String, deadline: TimeInterval?) -> String {
        guard !remote.contains("://") || remote.lowercased().hasPrefix("ssh://") else { return host }
        var name = host
        if !host.hasPrefix("-"), let output = try? run(["-G", host], timeout: 5, executable: "/usr/bin/ssh", deadline: deadline) { name = GitRepository.sshHostName(config: output) ?? host }
        return name == "ssh.github.com" ? "github.com" : name
    }
    /// Runs git without prompting for credentials, stopping it after `timeout` seconds.
    static func run(_ arguments: [String], timeout: TimeInterval, executable: String = "/usr/bin/git", deadline: TimeInterval? = nil) throws -> String {
        let limit = min(timeout, deadline.map { $0 - ProcessInfo.processInfo.systemUptime } ?? timeout)
        guard limit > 0 else { throw YmuxError.message("Pull request lookup timed out") }
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"; environment["SSH_ASKPASS_REQUIRE"] = "never"; environment["GIT_ASKPASS"] = "/usr/bin/false"
        let result = try ReviewProcess.run(executable, arguments, environment: environment, timeout: limit,
                                           outputLimit: ReviewRepository.outputLimit, errorLimit: 0)
        if result.timedOut { throw YmuxError.message("Pull request lookup timed out") }
        if result.tooLarge { throw YmuxError.message("Pull request lookup returned too much data") }
        guard result.status == 0 else { throw YmuxError.message("git exited with status \(result.status)") }
        return String(decoding: result.output, as: UTF8.self)
    }
}

/// A worktree's remotes and the commits a pull request from it could point at.
private struct WorktreeHeads {
    var path: String
    var remotes: [(name: String, url: String)]
    var commits: Set<String>
    /// The checked-out branch; nil when detached.
    var branch: String?
    static func read(_ path: String, deadline: TimeInterval? = nil) -> WorktreeHeads? {
        let git = { (arguments: [String]) in
            (try? GitWorktree.run(["-C", path] + arguments, timeout: 5, deadline: deadline))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let remotes = git(["config", "--get-regexp", #"^remote\..*\.url$"#]).split(separator: "\n").compactMap { line -> (String, String)? in
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0].hasPrefix("remote."), parts[0].hasSuffix(".url") else { return nil }
            return (String(parts[0].dropFirst(7).dropLast(4)), parts[1])
        }
        let commits = Set(["HEAD", "@{upstream}"].map { git(["rev-parse", "--verify", "--quiet", $0]) }.filter { $0.count >= 40 })
        let branch = git(["symbolic-ref", "--quiet", "--short", "HEAD"])
        return remotes.isEmpty || commits.isEmpty ? nil : WorktreeHeads(path: path, remotes: remotes, commits: commits, branch: branch.isEmpty ? nil : branch)
    }
    func remote(for repository: GitRepository) -> String? {
        remotes.first { remote in
            GitRepository(remote: remote.url).map { repository.accepts(remote: $0, ssh: !remote.url.contains("://") || remote.url.hasPrefix("ssh://")) } ?? false
        }?.name
    }
}
