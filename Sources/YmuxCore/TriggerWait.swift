import Foundation

/// A check's wait on a trigger: which trigger, its arguments and interval, and the
/// `LineWatch` that compares its lines. A `pr_watch` or `issue_watch` is the wait on a
/// built-in trigger (`github.pr`, `github.issues`), carried here with the same `LineWatch`,
/// so a check saved by an older version keeps its baseline, pending wake-up and failures.
public struct TriggerWait: Codable, Equatable, Sendable {
    public var name: String
    public var args: TriggerArgs
    public var everySeconds: Int
    /// The version the baseline's lines came from: `builtin`, or the approved script version
    /// that last ran for this wait. Nil until an approved version first runs for it. When the
    /// trigger's approved version changes, the wait switches to it and takes a new baseline.
    public var version: String?
    public var watch: LineWatch
    /// Pending check names from the latest successful github.pr poll.
    var pendingChecks: [String]?

    public init(name: String, args: TriggerArgs, everySeconds: Int, version: String? = nil, watch: LineWatch) {
        self.name = name; self.args = args; self.everySeconds = everySeconds; self.version = version; self.watch = watch
    }

    public var isBuiltin: Bool { BuiltinTriggers.ids.contains(name) }
    /// Polls are shared by every wait on the same trigger version with the same arguments.
    public func key(version: String) -> String {
        let hash = PortableSHA256.hash(data: Data(args.canonicalJSON.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(name)@\(version.prefix(12))#\(hash)"
    }
    /// What the lines depend on, besides the version. A change needs `rearm`.
    public func sameSource(as other: TriggerWait) -> Bool { name == other.name && args == other.args }
}

extension TriggerWait {
    init(_ watch: PullRequestWatch) {
        var args: TriggerArgs = ["url": .string(watch.url), "wake_on": .strings(watch.wakeOn), "ignore_authors": .strings(watch.ignoreAuthors),
                                 "ignore_bots": .boolean(watch.ignoreBots)]
        if let checks = watch.ignoreChecks, !checks.isEmpty { args["ignore_checks"] = .strings(checks) }
        self.init(name: BuiltinTriggers.pullRequestID, args: args, everySeconds: watch.everySeconds,
                  version: TriggerVersion.builtinVersion, watch: watch.watch)
        pendingChecks = watch.pendingChecks
    }
    init(_ watch: IssueWatch) {
        self.init(name: BuiltinTriggers.issuesID,
                  args: ["repo": .string(watch.repo), "authors": .strings(watch.authors), "labels": .strings(watch.labels), "comments": .boolean(watch.comments)],
                  everySeconds: watch.everySeconds, version: TriggerVersion.builtinVersion, watch: watch.watch)
    }
}

extension PullRequestWatch {
    /// The built-in trigger's wait as the watch it has always been.
    init?(_ wait: TriggerWait) {
        guard wait.name == BuiltinTriggers.pullRequestID, let url = wait.args["url"]?.stringValue else { return nil }
        self.init(url: url, wakeOn: wait.args["wake_on"]?.strings ?? PullRequestWatch.defaultKinds, ignoreAuthors: wait.args["ignore_authors"]?.strings ?? [],
                  ignoreBots: wait.args["ignore_bots"]?.bool ?? false, everySeconds: wait.everySeconds, watch: wait.watch,
                  ignoreChecks: wait.args["ignore_checks"]?.strings, pendingChecks: wait.pendingChecks)
    }
}

extension IssueWatch {
    init?(_ wait: TriggerWait) {
        guard wait.name == BuiltinTriggers.issuesID, let repo = wait.args["repo"]?.stringValue else { return nil }
        self.init(repo: repo, authors: wait.args["authors"]?.strings ?? [], labels: wait.args["labels"]?.strings ?? [],
                  comments: wait.args["comments"]?.bool ?? true, everySeconds: wait.everySeconds, watch: wait.watch)
    }
}

extension GoalCheck {
    /// A wait on GitHub pull request (#257): the `github.pr` trigger's wait, read and written as before.
    public var prWatch: PullRequestWatch? {
        get { trigger.flatMap(PullRequestWatch.init) }
        set {
            if let newValue { trigger = TriggerWait(newValue) }
            else if trigger?.name == BuiltinTriggers.pullRequestID { trigger = nil }
        }
    }
    /// A wait on new issues in a GitHub repository (#279): the `github.issues` trigger's wait.
    public var issueWatch: IssueWatch? {
        get { trigger.flatMap(IssueWatch.init) }
        set {
            if let newValue { trigger = TriggerWait(newValue) }
            else if trigger?.name == BuiltinTriggers.issuesID { trigger = nil }
        }
    }
    /// A wait on a script trigger, which no older version knows.
    public var scriptTrigger: TriggerWait? { trigger.flatMap { $0.isBuiltin ? nil : $0 } }
}
