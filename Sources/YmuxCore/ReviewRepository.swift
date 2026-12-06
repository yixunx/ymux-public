import Foundation

/// Read-only git access for guided reviews (#188). Every command runs without
/// credential prompts or optional locks (so it never contends with an agent's
/// own git commands for the index) and is stopped after a timeout. Call these
/// off the main thread.
public struct ReviewRepository: Sendable {
    /// The checkout's top-level folder.
    public let path: String

    /// Output larger than this is refused rather than read into memory.
    static let outputLimit = 64 * 1024 * 1024
    /// Files larger than this are shown without their unchanged lines, and
    /// untracked text files larger than this aren't read until asked.
    static let fileLimit = 4 * 1024 * 1024
    /// At most this much file content is read for one load, for context and
    /// for untracked files; the rest shows changed lines only, or "not loaded".
    public static let contentBudget = 32 * 1024 * 1024

    /// A git checkout (a linked worktree or a repository's main folder), by the
    /// absolute path of its top-level folder.
    public static func open(_ folder: String) throws -> ReviewRepository {
        guard folder.hasPrefix("/"), folder.count <= 4096, !folder.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw YmuxError.message("Use the absolute path of the git worktree")
        }
        let resolved = URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory), isDirectory.boolValue else { throw YmuxError.message("The worktree folder \(folder) does not exist") }
        let top = try git(resolved, ["rev-parse", "--show-toplevel"], timeout: 10).trimmingCharacters(in: .whitespacesAndNewlines)
        let topResolved = URL(fileURLWithPath: top).resolvingSymlinksInPath().standardizedFileURL.path
        guard topResolved == resolved else { throw YmuxError.message("\(folder) is inside the git checkout \(top); pass the checkout's top-level folder") }
        return ReviewRepository(path: resolved)
    }

    /// The full commit ID `revision` names.
    public func commit(_ revision: String) throws -> String {
        let revision = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !revision.isEmpty, revision.count <= 256, !revision.hasPrefix("-"), !revision.contains(".."),
              !revision.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }) else {
            throw YmuxError.message("\"\(revision)\" is not a commit name")
        }
        do { return try git(["rev-parse", "--verify", "--quiet", revision + "^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines) }
        catch { throw YmuxError.message("\"\(revision)\" is not a commit in \(path)") }
    }
    /// HEAD's commit, or nil before the first commit.
    public func head() -> String? { try? commit("HEAD") }
    /// The repository's name (#326), the same for its main checkout and every linked worktree:
    /// from git's common directory (`ReviewGuide.repositoryName(commonDirectory:)`). Nil if git
    /// can't say.
    public func repositoryName() -> String? {
        guard let dir = (try? git(["rev-parse", "--git-common-dir"], timeout: 10))?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty else { return nil }
        // Relative to the top-level folder git ran in (a main checkout's ".git").
        return ReviewGuide.repositoryName(commonDirectory: dir.hasPrefix("/") ? dir : URL(fileURLWithPath: path).appendingPathComponent(dir).path)
    }
    /// The checked-out branch, or nil when HEAD is detached.
    public func branch() -> String? {
        let name = (try? git(["symbolic-ref", "--quiet", "--short", "HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }
    /// The remote's default branch (`origin/HEAD`), else the first of origin/main,
    /// origin/master, main and master that exists.
    public func defaultBase() -> String? {
        if let symbolic = try? git(["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines), !symbolic.isEmpty { return symbolic }
        return ["origin/main", "origin/master", "main", "master"].first { (try? commit($0)) != nil }
    }
    public func mergeBase(_ a: String, _ b: String) throws -> String {
        do { return try git(["merge-base", a, b]).trimmingCharacters(in: .whitespacesAndNewlines) }
        catch { throw YmuxError.message("\(a) and \(b) have no common history") }
    }
    public func isAncestor(_ a: String, of b: String) -> Bool { (try? git(["merge-base", "--is-ancestor", a, b])) != nil }
    /// How many commits `head` has that `from` doesn't (two commit IDs), or nil when git can't say.
    public func commitCount(from: String, to head: String) -> Int? {
        (try? git(["rev-list", "--count", from + ".." + head])).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    static let diffOptions = ["-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames", "--full-index",
                              "--histogram", "--indent-heuristic", "--submodule=short", "--src-prefix=a/", "--dst-prefix=b/", "-U0", "--inter-hunk-context=0"]

    /// The committed change from `base` to `head` (two commit IDs).
    public func diff(base: String, head: String) throws -> ReviewDiff {
        try ReviewDiff.parse(try git(Self.diffOptions + [base, head, "--"], timeout: 60))
    }

    /// A commit's own change (against its first parent) for a preview under a
    /// reply (R4-3): small and quick, or an error saying it's too large to show.
    public static let commitPreviewLimit = 1024 * 1024
    public func commitDiff(_ revision: String) throws -> ReviewDiff {
        let commit = try commit(revision), parent = try self.commit(commit + "^")
        return try ReviewDiff.parse(String(decoding: try Self.run(path, Self.diffOptions + [parent, commit, "--"], timeout: 10, outputLimit: Self.commitPreviewLimit), as: UTF8.self))
    }

    /// Changes not in any commit: staged and unstaged edits against HEAD, plus
    /// every untracked file that isn't ignored (#188 review F3). Untracked text
    /// is read within `budget`; a file over the per-file limit or past the budget
    /// keeps its entry and line count but no content (`unloadedLines`) until it's
    /// named in `load` (F6). A symlink is its target path, as git records it, and
    /// is never followed (F4).
    public func uncommitted(load: Set<String> = [], budget: Int = contentBudget) throws -> ReviewDiff {
        var files: [ReviewDiffFile] = []
        if head() != nil { files = try ReviewDiff.parse(try git(Self.diffOptions + ["HEAD", "--"], timeout: 60)).files }
        let untracked = try git(["ls-files", "--others", "--exclude-standard", "-z"], timeout: 30).split(separator: "\0").map(String.init)
        var used = 0
        for name in untracked {
            var file = ReviewDiffFile(path: name)
            file.status = .added; file.untracked = true
            switch entry(name) {
            case .missing: file.notice = "It disappeared while ymux was reading the checkout."
            case .folder: file.notice = "An untracked folder (for example a nested repository); git lists it without its files."
            case .symlink(let target):
                file.symlink = true; file.newMode = "120000"
                file.hunks = [ReviewHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1, added: [target], newMissingNewline: true)]
            case .file(let url, let size):
                file.byteSize = size
                if Self.looksBinary(url) { file.binary = true; break }
                if load.contains(name) || (size <= Self.fileLimit && used + size <= budget), let data = try? Data(contentsOf: url) {
                    used += data.count
                    let lines = reviewLines(data)
                    if !lines.isEmpty { file.hunks = [ReviewHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: lines.count, added: lines, newMissingNewline: data.last != 10)] }
                } else {
                    file.unloadedLines = Self.countLines(url)
                }
            }
            files.append(file)
        }
        return ReviewDiff.number(files, wholeFileLineLimit: ReviewDiff.wholeFileLineLimit)
    }

    /// How many files `uncommitted` lists, without reading any of them (#291): the banner's
    /// count after HEAD moved. The same two scans, but untracked files aren't opened.
    public func uncommittedCount() throws -> Int {
        var changed = 0
        if head() != nil {
            changed = try git(["-c", "core.quotePath=false", "diff", "--name-only", "-z", "--no-ext-diff", "--no-textconv", "--find-renames", "HEAD", "--"], timeout: 60)
                .split(separator: "\0").count
        }
        return changed + (try git(["ls-files", "--others", "--exclude-standard", "-z"], timeout: 30).split(separator: "\0").count)
    }

    enum Entry { case missing, folder, symlink(String), file(URL, Int) }
    /// What is at `name` in the checkout, without following a symlink, and only
    /// if it is inside the checkout once its folders' links are resolved.
    func entry(_ name: String) -> Entry {
        let url = URL(fileURLWithPath: path).appendingPathComponent(name).standardizedFileURL
        guard url.path.hasPrefix(path + "/") else { return .missing }
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        guard parent == path || parent.hasPrefix(path + "/") else { return .missing }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFLNK: return .symlink((try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) ?? "")
        case S_IFDIR: return .folder
        case S_IFREG: return .file(url, Int(info.st_size))
        default: return .missing
        }
    }
    /// git's test: a NUL byte in the first 8,000 bytes.
    static func looksBinary(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 8000))?.contains(0) ?? false
    }
    /// Lines in a file as git counts them, read in chunks.
    static func countLines(_ url: URL) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        var count = 0, last: UInt8 = 10, any = false
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            any = true
            count += chunk.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            last = chunk.last!
        }
        return any && last != 10 ? count + 1 : count
    }

    /// File contents at commits, by "commit:path". `cat-file --batch-check` first
    /// gives each blob's size, so only text blobs within the per-file limit and
    /// the budget are read (#188 review F8); missing, binary and skipped files are
    /// left out, and the caller shows those without unchanged lines.
    public func files(_ specs: [(commit: String, path: String)], budget: Int = contentBudget) throws -> [String: [String]] {
        let unique = Array(Set(specs.map { $0.commit + ":" + $0.path })).filter { !$0.contains("\n") }.sorted()
        guard !unique.isEmpty else { return [:] }
        let checks = String(decoding: try Self.run(path, ["cat-file", "--batch-check"], timeout: 60, input: Data((unique.joined(separator: "\n") + "\n").utf8)), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var wanted: [(spec: String, object: String, size: Int)] = [], total = 0
        for (spec, line) in zip(unique, checks) {
            let parts = line.split(separator: " ")
            guard parts.count == 3, parts[1] == "blob", let size = Int(parts[2]), size <= Self.fileLimit, total + size <= budget else { continue }
            wanted.append((spec, String(parts[0]), size)); total += size
        }
        guard !wanted.isEmpty else { return [:] }
        let output = try Self.run(path, ["cat-file", "--batch"], timeout: 60, input: Data((wanted.map(\.object).joined(separator: "\n") + "\n").utf8),
                                  outputLimit: total + wanted.count * 128 + 1024)
        var result: [String: [String]] = [:], index = output.startIndex
        for item in wanted {
            guard index < output.endIndex, let newline = output[index...].firstIndex(of: 10) else { break }
            let parts = String(decoding: output[index..<newline], as: UTF8.self).split(separator: " ")
            index = output.index(after: newline)
            guard parts.count == 3, let size = Int(parts[2]) else { continue }
            let end = output.index(index, offsetBy: size, limitedBy: output.endIndex) ?? output.endIndex
            let body = output[index..<end]
            index = end < output.endIndex ? output.index(after: end) : end // trailing newline
            guard !body.contains(0) else { continue }
            result[item.spec] = reviewLines(Data(body))
        }
        return result
    }
    /// A regular file in the working folder, or nil when missing, binary, too large,
    /// a symlink, or outside the checkout once its folders' links are resolved (F4).
    public func workingFile(_ name: String) -> [String]? {
        guard case .file(let url, let size) = entry(name), size <= Self.fileLimit, let data = try? Data(contentsOf: url), !data.contains(0) else { return nil }
        return reviewLines(data)
    }

    /// Fetches the branch's upstream (no credential prompts) and reports how the
    /// checkout compares with it. The checkout itself is never changed.
    public func fetchUpstream() throws -> String {
        guard let upstream = (try? git(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"]))?.trimmingCharacters(in: .whitespacesAndNewlines), !upstream.isEmpty else {
            return "This branch has no upstream branch to fetch."
        }
        let remote = upstream.split(separator: "/").first.map(String.init) ?? "origin"
        _ = try git(["fetch", "--quiet", remote], timeout: 60)
        let counts = try git(["rev-list", "--left-right", "--count", "HEAD...@{upstream}"]).split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard counts.count == 2 else { return "Fetched \(upstream)." }
        let (ahead, behind) = (counts[0], counts[1])
        if behind == 0 { return ahead == 0 ? "\(upstream) has no commits that aren't in this checkout." : "Fetched \(upstream); this checkout has \(ahead) commit\(ahead == 1 ? "" : "s") it doesn't have yet (not pushed)." }
        return "\(upstream) has \(behind) commit\(behind == 1 ? "" : "s") that aren't in this checkout. They appear here once the checkout includes them (for example after a pull)."
    }

    /// The name of this checkout's remote that is `repository`, matched by its URL
    /// as pull request links are (#171), or nil.
    public func remote(for repository: GitRepository) -> String? {
        let output = (try? git(["config", "--get-regexp", #"^remote\..*\.url$"#])) ?? ""
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[0].hasPrefix("remote."), parts[0].hasSuffix(".url"), let other = GitRepository(remote: parts[1]) else { continue }
            if repository.accepts(remote: other, ssh: !parts[1].contains("://") || parts[1].hasPrefix("ssh://")) { return String(parts[0].dropFirst(7).dropLast(4)) }
        }
        return nil
    }

    /// Fetch for the checkout of someone else's pull request (#195): fetches the
    /// remote's branches (so the PR's target branch is current) and the PR's head
    /// (`refs/pull/N/head`), then moves the checkout to that head when that loses
    /// nothing: HEAD is detached, nothing is uncommitted, and HEAD's commits are
    /// all in the new head, a head a guide version was written for (`known`) or
    /// the PR head this checkout's previous Fetch read. Otherwise it only says
    /// what it found. Returns the sentence the page shows.
    public func fetchPullRequest(number: Int, remote: String, known: Set<String>) throws -> String {
        guard !remote.isEmpty, remote.count <= 256, !remote.hasPrefix("-"), !remote.contains(where: { $0.isWhitespace || $0.isNewline || $0 == ":" }) else {
            throw YmuxError.message("\"\(remote)\" is not a remote name")
        }
        let label = "PR #\(number)"
        // The PR head an earlier Fetch read, from this checkout's own FETCH_HEAD, before fetching replaces it.
        var known = known
        if let previous = previousFetch(of: "refs/pull/\(number)/head") { known.insert(previous) }
        _ = try git(["fetch", "--quiet", remote], timeout: 60)
        _ = try git(["fetch", "--quiet", remote, "refs/pull/\(number)/head"], timeout: 60)
        let fetched = try git(["rev-parse", "--verify", "--quiet", "FETCH_HEAD^{commit}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = head() else { throw YmuxError.message("This checkout has no commits") }
        func short(_ sha: String) -> String { String(sha.prefix(7)) }
        if fetched == current { return "\(label) has no commits that aren't in this checkout (head \(short(current)))." }
        let forward = isAncestor(current, of: fetched)
        if !forward, isAncestor(fetched, of: current) {
            return "This checkout has commits that \(label) doesn't (head \(short(current)), the PR is at \(short(fetched))), so ymux didn't move it."
        }
        let what: String
        if forward { let n = commitCount(from: current, to: fetched) ?? 0; what = "\(label) has \(n) new commit\(n == 1 ? "" : "s")" }
        else { what = "\(label) was force-pushed or rebased" }
        if let branch = branch() {
            return what + " (head \(short(fetched))). The checkout is on branch \(branch), so ymux didn't move it; check out \(short(fetched)) there, or ask the lead to."
        }
        if !forward, !known.contains(where: { $0 == current || isAncestor(current, of: $0) }) {
            return what + " (head \(short(fetched))). The checkout's HEAD (\(short(current))) isn't a commit this guide was written for, so ymux didn't move it, to keep whatever it holds."
        }
        let dirty = try git(["status", "--porcelain", "--untracked-files=no"]).contains { !$0.isWhitespace }
        if dirty { return what + " (head \(short(fetched))). The checkout has uncommitted changes, so ymux didn't move it." }
        _ = try git(["-c", "core.hooksPath=/dev/null", "-c", "advice.detachedHead=false", "checkout", "--quiet", "--detach", fetched], timeout: 60)
        return what + "; the checkout moved from \(short(current)) to \(short(fetched))."
    }

    /// The commit FETCH_HEAD (this checkout's own) records for `ref`, if its last fetch read it.
    func previousFetch(of ref: String) -> String? {
        guard var file = (try? git(["rev-parse", "--git-path", "FETCH_HEAD"]))?.trimmingCharacters(in: .whitespacesAndNewlines), !file.isEmpty else { return nil }
        if !file.hasPrefix("/") { file = path + "/" + file }
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.contains("'" + ref + "'") {
            let sha = line.prefix { !$0.isWhitespace }
            if sha.count >= 40, sha.allSatisfy(\.isHexDigit) { return String(sha) }
        }
        return nil
    }

    func git(_ arguments: [String], timeout: TimeInterval = 30) throws -> String {
        try Self.git(path, arguments, timeout: timeout)
    }
    static func git(_ folder: String, _ arguments: [String], timeout: TimeInterval = 30) throws -> String {
        String(decoding: try run(folder, arguments, timeout: timeout), as: UTF8.self)
    }

    /// `/usr/bin/git`, else the first `git` on PATH (a Linux server may have it elsewhere).
    static let gitPath: String = {
        let fixed = "/usr/bin/git"
        if FileManager.default.isExecutableFile(atPath: fixed) { return fixed }
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init) + ["/usr/local/bin", "/opt/homebrew/bin"]
        return folders.map { ($0 as NSString).appendingPathComponent("git") }.first { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) } ?? fixed
    }()

    /// Runs git in `folder` without prompting for credentials or taking optional
    /// locks. Its process group is stopped at `timeout` (SIGTERM, then SIGKILL)
    /// and its output is capped; throws git's error message (#188 review F9).
    static func run(_ folder: String, _ arguments: [String], timeout: TimeInterval, input: Data? = nil, outputLimit: Int = outputLimit) throws -> Data {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"; environment["SSH_ASKPASS_REQUIRE"] = "never"; environment["GIT_ASKPASS"] = "/usr/bin/false"
        environment["GIT_OPTIONAL_LOCKS"] = "0"; environment["GIT_PAGER"] = "cat"; environment["LC_ALL"] = "C"
        environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        let result = try ReviewProcess.run(gitPath, ["-C", folder] + arguments, environment: environment, input: input, timeout: timeout, outputLimit: outputLimit)
        let command = arguments.first { !$0.hasPrefix("-") && !$0.contains("=") } ?? "git"
        if result.tooLarge { throw YmuxError.message("git \(command) produced more than \(outputLimit / 1024 / 1024) MB of output") }
        if result.timedOut { throw YmuxError.message("git \(command) didn't finish within \(Int(max(1, timeout.rounded()))) seconds and was stopped") }
        guard result.status == 0 else {
            let text = String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw YmuxError.message(text.isEmpty ? "git exited with status \(result.status)" : String(text.prefix(2000)))
        }
        return result.output
    }
}
