import Foundation
import YmuxProtocol

extension GoalMoveGit {
    static func checkoutBlockers(_ checkouts: [HostAPI.MovePreflight.Checkout], fullRepositories: [String]) -> [String] {
        checkouts.compactMap { checkout in
            if let problem = checkout.problem { return "\(checkout.path): \(problem)" }
            let full = wantsFullBundle(checkout.repository, fullRepositories: fullRepositories)
            return bundleBlocker(path: checkout.path, partial: checkout.partialClone == true, full: full, hasBase: checkout.hasBundleBase != false)
        }
    }

    static func wantsFullBundle(_ repository: String, fullRepositories: [String]) -> Bool {
        repository.isEmpty || fullRepositories.contains { sameRepository($0, repository) }
    }

    static func repositoryRoots(configured: [String], gitRoot: String?, home: URL) -> [String] {
        let defaults = ["git", "src", "code", "repos", "projects", "work", "Developer"].map { home.appendingPathComponent($0).path } + [home.path]
        let candidates = configured.isEmpty ? [gitRoot].compactMap { $0 } + defaults : configured
        var paths: Set<String> = []
        return candidates.compactMap { candidate in
            let path = candidate.hasPrefix("~/") ? home.path + candidate.dropFirst() : candidate
            guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            return paths.insert(realPath(standardized)).inserted ? standardized : nil
        }
    }

    /// The target uses its own shell's Git executable search path and SSH agent.
    /// Pass only these settings, so an agent's Git repository or index overrides
    /// in shell startup files do not change which repository the move touches.
    static func targetEnvironment(_ login: [String: String]) -> [String: String] {
        login.filter { $0.key == "PATH" || $0.key == "SSH_AUTH_SOCK" }
    }

    static func probeOrigin(_ origin: String, roots: [String], environment: [String: String]) -> String? {
        guard let path = originClonePath(origin, roots: roots),
              (try? run("/", ["ls-remote", "--exit-code", "--", origin, "refs/heads/*"], environment: originEnvironment(environment), timeout: 15)) != nil else { return nil }
        return path.path
    }

    /// A plain clone under the first repository root. Install a completed clone
    /// atomically so concurrent moves cannot find or reuse a half-written clone.
    static func cloneOrigin(_ origin: String, roots: [String], environment: [String: String]) throws -> String {
        if let found = findRepository(origin, roots: roots) { return found }
        guard let planned = originClonePath(origin, roots: roots) else {
            throw YmuxError.message("No repository folder is available on the target. Configure one, then retry the move.")
        }
        let fm = FileManager.default
        let root = planned.deletingLastPathComponent()
        let scratch = root.appendingPathComponent(".ymux-clone-" + UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: scratch) }
            let clone = scratch.appendingPathComponent("clone")
            _ = try run(root.path, ["clone", "-q", "--no-local", "--", origin, clone.path], environment: originEnvironment(environment), timeout: 600)
            while let path = originClonePath(origin, roots: roots) {
                if let found = findRepository(origin, roots: roots) { return found }
                do { try fm.moveItem(at: clone, to: path); return path.path }
                catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
            }
            throw YmuxError.message("No free folder is available under \(root.path)")
        } catch {
            throw YmuxError.message("The target couldn't clone from origin into \(planned.path). Check origin access on the target or put a clone in a repository folder, then retry the move. \(error.localizedDescription)")
        }
    }

    private static func originClonePath(_ origin: String, roots: [String]) -> URL? {
        guard let root = roots.first else { return nil }
        let folder = URL(fileURLWithPath: root, isDirectory: true)
        let name = normalized(origin).split(separator: "/").last.map(String.init) ?? ""
        let basename = name.isEmpty || name.hasPrefix(".") ? "repository" : name
        let fm = FileManager.default
        for number in 1...1000 {
            let path = folder.appendingPathComponent(number == 1 ? basename : "\(basename)-\(number)")
            if !fm.fileExists(atPath: path.path), (try? fm.destinationOfSymbolicLink(atPath: path.path)) == nil { return path }
        }
        return nil
    }

    private static func originEnvironment(_ environment: [String: String]) -> [String: String] {
        var environment = environment
        // A source may name a normal Git URL, including a local repository. Do not
        // run arbitrary remote helpers or git's ext:: shell transport on the target.
        environment["GIT_ALLOW_PROTOCOL"] = "file:git:http:https:ssh"
        return environment
    }
}
