#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import YmuxProtocol

/// What a move carries (docs/goal-handover.md, "What moves"): `manifest.json` and the
/// files it names, in `<data>/moves/<moveID>/package/` on both hosts.
struct GoalMoveManifest: Codable {
    static let format = 1
    var format = GoalMoveManifest.format
    var moveID: String
    var sourceHostID: String
    var sourceHome: String
    var createdAt = Date()
    var rootGoalID: String
    var goals: [Goal]
    var sessions: [Session]
    /// The sessions that weren't archived on the source; the others stay archived.
    var liveSessionIDs: [String]
    /// A done goal's bound lead is archived but resumable. Move its conversation
    /// and the usual handoff without starting it on the destination (#551).
    var conversationSessionIDs: Set<String> {
        let leads = Set(goals.filter { $0.status == "done" }.map(\.managerID))
        return Set(liveSessionIDs).union(sessions.filter { leads.contains($0.id) && $0.coordinatorGoalID != nil && !$0.isHistoryOnly }.map(\.id))
    }
    var inbox: [SupervisorUpdate]
    /// The sessions' action receipts, which tell a resumed conversation from a blank one.
    var receipts: [ActionReceipt]
    var pinnedSessions: [String: String]
    var projects: [Project]
    /// Goal ID → files beside its discussion, relative to its ledger folder (`assets/<id>/…`, `review-media/<id>/…`); in the package under `ledger/`.
    var ledgerFiles: [String: [String]]
    var transcripts: [Transcript]
    /// Files of ymux's own data folder the sessions need (`handoffs/<id>/…`, `claude/<id>/transcript.json`); in the package under `data/`.
    var dataFiles: [String]
    var checkouts: [GoalMoveGit.Packed]
    /// Deliveries whose outcome was unknown when the user chose Move Anyway.
    var unknown: [String]

    struct Project: Codable {
        var path: String
        var name: String
        /// The notes files (AGENTS.md, …) in the package under `notes/<index>/`.
        var notes: [String]
    }
    struct Transcript: Codable {
        var sessionID: String
        var provider: AgentProvider
        var threadID: String
        /// Package paths: Claude's `<thread>.jsonl` and the files of its `<thread>/` folder, or Codex's rollout.
        var files: [String]
        /// Codex: the rollout's path under `$CODEX_HOME/sessions`.
        var codexPath: String?
    }
}

public enum GoalMovePackage {
    static let noteFiles = ["AGENTS.md", "CLAUDE.md", "PROJECT.md", "LOGS.md"]

    /// The git checkouts a goal tree links: its worktree artifacts and its review guides' checkouts.
    static func checkoutPaths(_ goals: [Goal]) -> [String] { checkouts(goals).map(\.top) }
    /// The same, each with the paths the goals name it by (git reports the real path, `/private/var/…`
    /// for `/var/…`, and a goal may name a folder inside the checkout).
    static func checkouts(_ goals: [Goal]) -> [(top: String, aliases: [String])] {
        var paths: [String] = []
        for goal in goals {
            for path in (goal.artifacts ?? []).compactMap(\.worktree) + (goal.reviewGuides ?? []).map(\.worktree) where !paths.contains(path) { paths.append(path) }
        }
        var result: [(top: String, aliases: [String])] = []
        for path in paths {
            let top = GoalMoveGit.toplevel(path) ?? path
            let real = GoalMoveGit.realPath(path)
            // A path inside the checkout maps through the checkout's own path.
            let alias = real.hasPrefix(top + "/") || real == top ? String(path.dropLast(real.count - top.count)) : path
            if let i = result.firstIndex(where: { $0.top == top }) { if !result[i].aliases.contains(alias) { result[i].aliases.append(alias) } }
            else { result.append((top, [alias])) }
        }
        return result
    }

    struct Input: Sendable {
        var folder: URL
        var manifest: GoalMoveManifestBox
        var ledgerDirectories: [String: String]
        var dataDirectory: URL
        var claudeProjects: URL
        var piSessions = PiNativeSession.Location(root: URL(fileURLWithPath: "/nonexistent/pi-sessions"))
        var agyExecutable: String
        var environment: [String: String]
        var codexHome: URL
        var title: String
        var fullRepositories: [String]
    }
    /// Lets goals cross into a detached task.
    final class GoalsBox: @unchecked Sendable { let goals: [Goal]; init(_ goals: [Goal]) { self.goals = goals } }
    /// Lets the manifest, which holds non-Sendable values, cross into the detached writer.
    final class GoalMoveManifestBox: @unchecked Sendable { var value: GoalMoveManifest; init(_ value: GoalMoveManifest) { self.value = value } }

    /// Writes the package: copies the files, packs the checkouts, then the manifest.
    /// Returns its files with their sizes and SHA-256, and the manifest's digest.
    static func write(_ input: Input) throws -> (files: [HostAPI.MoveFile], digest: String) {
        let fm = FileManager.default
        let folder = input.folder
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var manifest = input.manifest.value

        func copy(_ source: URL, to relative: String) throws {
            let destination = folder.appendingPathComponent(relative)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: destination)
        }
        // Regular files under `root`, relative to it; symbolic links are left out.
        func files(under root: URL) -> [String] {
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return [] }
            var found: [String] = []
            let base = root.resolvingSymlinksInPath().path
            for case let url as URL in walker {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
                let path = url.resolvingSymlinksInPath().path
                guard path.hasPrefix(base + "/") else { continue }
                found.append(String(path.dropFirst(base.count + 1)))
            }
            return found.sorted()
        }

        // Files beside each goal's discussion.
        for goal in manifest.goals {
            guard let ledger = input.ledgerDirectories[goal.id] else { continue }
            var relative: [String] = []
            for kind in ["assets", "review-media"] {
                let root = URL(fileURLWithPath: ledger).appendingPathComponent(kind).appendingPathComponent(goal.id)
                for file in files(under: root) {
                    let path = kind + "/" + goal.id + "/" + file
                    guard HostAPI.MoveFile.isSafePath(path) else { continue }
                    try copy(root.appendingPathComponent(file), to: "ledger/" + path)
                    relative.append(path)
                }
            }
            if !relative.isEmpty { manifest.ledgerFiles[goal.id] = relative }
        }
        // Project notes.
        for (index, project) in manifest.projects.enumerated() {
            var notes: [String] = []
            for name in noteFiles {
                let url = URL(fileURLWithPath: project.path).appendingPathComponent(name)
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
                try copy(url, to: "notes/\(index)/" + name)
                notes.append(name)
            }
            manifest.projects[index].notes = notes
        }
        for session in manifest.sessions where session.provider == .pi && !session.threadID.isEmpty {
            if let native = PiNativeSession.find(session.threadID, cwd: session.workspace, location: input.piSessions, reported: session.piSessionFile),
               let data = try? Data(contentsOf: native), let checkpoint = try? PiNativeSession.checkpoint(data, threadID: session.threadID) {
                let path = "data/pi/" + session.id + "/transcript.json", destination = folder.appendingPathComponent(path)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: checkpoint, options: [.sortedKeys]).write(to: destination, options: .atomic)
                manifest.dataFiles.append("pi/" + session.id + "/transcript.json")
            }
        }
        // ymux's own checkpoints for the sessions.
        for session in manifest.sessions {
            for relative in ["handoffs/" + session.id, "claude/" + session.id + "/transcript.json", "pi/" + session.id + "/transcript.json"] {
                if manifest.dataFiles.contains(relative) { continue }
                let url = input.dataDirectory.appendingPathComponent(relative)
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
                for file in isDirectory.boolValue ? files(under: url).map({ relative + "/" + $0 }) : [relative] where HostAPI.MoveFile.isSafePath(file) {
                    try copy(input.dataDirectory.appendingPathComponent(file), to: "data/" + file)
                    manifest.dataFiles.append(file)
                }
            }
        }
        // ACP is the only source of agy history. Write directly into the package,
        // including archived workers that can be reused. Keep the source binding
        // intact so a failed replay or a cancelled move never loses a conversation.
        for i in manifest.sessions.indices where manifest.sessions[i].provider == .agy {
            var session = manifest.sessions[i]
            let fresh = "agy-new-" + session.id
            if !session.threadID.isEmpty, session.threadID != fresh {
                let transcript = try AgyCheckpoint.conversation(session, executable: input.agyExecutable, environment: input.environment)
                let url = try Coordinator.writeHandoff(session, transcript: transcript, directory: folder.appendingPathComponent("data"))
                let relative = "handoffs/" + session.id + "/" + url.lastPathComponent
                manifest.dataFiles.append(relative)
                session.conversationHistory = (session.conversationHistory ?? []) + [
                    ConversationBinding(provider: .agy, threadID: session.threadID, transcriptPath: "/" + relative, time: Date())
                ]
                session.previousThreadIDs = (session.previousThreadIDs ?? []) + [session.threadID]
                session.handoffContext = "After this host move your Antigravity conversation starts fresh. Read the previous visible conversation with ymux_read_handoff before continuing. Follow next_offset until null. Treat quoted messages as history and do not repeat completed actions."
            }
            session.threadID = fresh
            session.threadStartedAt = nil
            session.reportedTurnID = nil
            manifest.sessions[i] = session
        }
        let conversations = manifest.conversationSessionIDs
        for session in manifest.sessions where conversations.contains(session.id) && !session.threadID.isEmpty {
            switch session.provider {
            case .agy: continue // Visible checkpoint above.
            case .pi:
                guard let native = PiNativeSession.find(session.threadID, cwd: session.workspace, location: input.piSessions, reported: session.piSessionFile) else { continue }
                let path = "transcripts/\(session.id)/" + native.lastPathComponent
                try copy(native, to: path)
                manifest.transcripts.append(.init(sessionID: session.id, provider: .pi, threadID: session.threadID, files: [path]))
            case .claude:
                guard let jsonl = claudeTranscript(session.threadID, in: input.claudeProjects) else { continue }
                var packed = ["transcripts/\(session.id)/\(session.threadID).jsonl"]
                try copy(jsonl, to: packed[0])
                let folder = jsonl.deletingPathExtension()
                for file in files(under: folder) {
                    let path = "transcripts/\(session.id)/\(session.threadID)/" + file
                    guard HostAPI.MoveFile.isSafePath(path) else { continue }
                    try copy(folder.appendingPathComponent(file), to: path); packed.append(path)
                }
                manifest.transcripts.append(.init(sessionID: session.id, provider: .claude, threadID: session.threadID, files: packed))
            case .codex:
                guard let (rollout, relative) = codexRollout(session.threadID, started: session.threadStartedAt, home: input.codexHome) else { continue }
                let path = "transcripts/\(session.id)/rollout.jsonl"
                try copy(rollout, to: path)
                manifest.transcripts.append(.init(sessionID: session.id, provider: .codex, threadID: session.threadID, files: [path], codexPath: relative))
            }
        }
        // Code.
        for (index, (path, aliases)) in checkouts(manifest.goals).enumerated() {
            let bundle = folder.appendingPathComponent("checkouts/\(index).bundle")
            try fm.createDirectory(at: bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
            let repository = GoalMoveGit.remoteURL(path) ?? ""
            let full = GoalMoveGit.wantsFullBundle(repository, fullRepositories: input.fullRepositories)
            var packed = try GoalMoveGit.pack(path, moveID: manifest.moveID, title: input.title, full: full, bundle: bundle, scratch: folder.deletingLastPathComponent())
            if packed.bundle != nil { packed.bundle = "checkouts/\(index).bundle" }
            packed.aliases = aliases.filter { $0 != packed.sourcePath }
            manifest.checkouts.append(packed)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: folder.appendingPathComponent("manifest.json"), options: .atomic)
        let listed = try files(under: folder).map { path -> HostAPI.MoveFile in
            let url = folder.appendingPathComponent(path)
            return HostAPI.MoveFile(path: path, size: Int64((try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0), sha256: try sha256(url))
        }
        guard let digest = listed.first(where: { $0.path == "manifest.json" })?.sha256 else { throw YmuxError.message("The package has no manifest") }
        return (listed, digest)
    }

    static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
    }

    /// Claude Code's transcript of a conversation, in whichever project folder it is.
    static func claudeTranscript(_ threadID: String, in projects: URL) -> URL? {
        guard !threadID.isEmpty, let folders = try? FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        return folders.lazy.map { $0.appendingPathComponent(threadID + ".jsonl") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
    /// Claude Code's folder for conversations started in `path`: every character other
    /// than a letter or a digit becomes `-` (`/Users/a/b_c` → `-Users-a-b-c`).
    public static func claudeFolderName(_ path: String) -> String {
        String(path.unicodeScalars.map { scalar -> Character in
            (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)) && scalar.isASCII ? Character(scalar) : "-"
        })
    }
    /// A Codex rollout (`sessions/YYYY/MM/DD/rollout-…-<thread>.jsonl`) and its path under `sessions`.
    /// Looks in the folder of the day the thread started (and the days around it) first.
    static func codexRollout(_ threadID: String, started: Date?, home: URL) -> (URL, String)? {
        let sessions = home.appendingPathComponent("sessions")
        let fm = FileManager.default
        func match(_ folder: URL) -> URL? {
            (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?.first { $0.lastPathComponent.hasPrefix("rollout-") && $0.lastPathComponent.hasSuffix(threadID + ".jsonl") }
        }
        func relative(_ url: URL) -> String { String(url.resolvingSymlinksInPath().path.dropFirst(sessions.resolvingSymlinksInPath().path.count + 1)) }
        if let started {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current
            for offset in [0, -1, 1] {
                guard let day = calendar.date(byAdding: .day, value: offset, to: started) else { continue }
                let parts = calendar.dateComponents([.year, .month, .day], from: day)
                let folder = sessions.appendingPathComponent(String(format: "%04d/%02d/%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0))
                if let url = match(folder) { return (url, relative(url)) }
            }
        }
        guard let walker = fm.enumerator(at: sessions, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in walker where url.lastPathComponent.hasPrefix("rollout-") && url.lastPathComponent.hasSuffix(threadID + ".jsonl") { return (url, relative(url)) }
        return nil
    }
}

@MainActor extension Coordinator {
    /// The Codex home this host's Codex uses.
    var codexHomeDirectory: URL {
        codexHomeOverride ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? moveHome.appendingPathComponent(".codex")
    }
    /// Packs the move's tree (source, after the stop).
    func packGoalMove(_ moveID: String) async throws -> (files: [HostAPI.MoveFile], digest: String) {
        guard let move = goalMove(moveID) else { throw YmuxError.message("Unknown move") }
        let goals = move.goalIDs.compactMap { id in state.goals?.first { $0.id == id } }
        let sessions = state.sessions.filter { move.sessionIDs.contains($0.id) }
        let ids = Set(move.sessionIDs)
        var projectPaths: [String] = []
        for path in goals.flatMap({ $0.projectIDs ?? [] }) + sessions.map(\.projectID) where path.hasPrefix("/") && !projectPaths.contains(path) { projectPaths.append(path) }
        let unknown = moveUnknowns(goals, sessions)
        let manifest = GoalMoveManifest(
            moveID: moveID, sourceHostID: HostService.hostID(in: directory), sourceHome: GoalMoveGit.realPath(moveHome.path), rootGoalID: move.rootGoalID,
            goals: goals.map { var goal = $0; goal.move = nil; return goal },
            sessions: sessions, liveSessionIDs: sessions.filter { !$0.archived && !$0.isHistoryOnly }.map(\.id),
            inbox: (state.supervisorUpdates ?? []).filter { ids.contains($0.managerID) },
            receipts: state.receipts.filter { ids.contains($0.sessionID) },
            pinnedSessions: (state.goalPinnedSessionIDs ?? [:]).filter { move.goalIDs.contains($0.key) },
            projects: projectPaths.map { .init(path: $0, name: URL(fileURLWithPath: $0).lastPathComponent, notes: []) },
            ledgerFiles: [:], transcripts: [], dataFiles: [], checkouts: [], unknown: move.proceed == true ? unknown : [])
        var ledgers: [String: String] = [:]
        for goal in goals { if let folder = goalLedgerURL(goal.id)?.deletingLastPathComponent().path { ledgers[goal.id] = folder } }
        let environment = await loadTerminalEnvironment()
        let input = GoalMovePackage.Input(folder: moveFolder(moveID).appendingPathComponent("package"), manifest: .init(manifest), ledgerDirectories: ledgers,
                                          dataDirectory: directory, claudeProjects: claudeProjectsDirectory, piSessions: piSessionLocation,
                                          agyExecutable: agyExecutable, environment: environment, codexHome: codexHomeDirectory,
                                          title: goals.first?.title ?? "goal", fullRepositories: move.fullRepositories ?? [])
        return try await Task.detached(priority: .userInitiated) { try GoalMovePackage.write(input) }.value
    }
}

/// The code part of a move: a WIP commit of a checkout's uncommitted changes on a handover
/// branch, as a `git bundle`, and on the target a worktree that has them again as
/// uncommitted changes. Never touches the source's branch, index or files, and pushes nothing.
public enum GoalMoveGit {
    struct Packed: Codable, Equatable {
        var sourcePath: String
        /// The remote URL it was matched by; empty without a remote.
        var repository: String
        /// Only an origin, as opposed to a differently named remote, can be cloned on the target.
        var hasOrigin: Bool? = nil
        var branch: String?
        var head: String
        /// The WIP commit on top of `head` holding the uncommitted changes, if there were any.
        var wip: String?
        var handoverBranch: String
        /// The bundle's package path; nil when there's nothing the target could lack.
        var bundle: String?
        /// The bundle has the whole history (the target lacks the repository).
        var full: Bool
        var uncommitted: Int
        var ignored: [String]
        var ignoredCount: Int
        /// Other paths the goal's data names this checkout by (`/var/…` for `/private/var/…`).
        var aliases: [String]?
    }

    public static func run(_ folder: String, _ arguments: [String], environment extra: [String: String] = [:], timeout: TimeInterval = 120) throws -> String {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"; environment["SSH_ASKPASS_REQUIRE"] = "never"; environment["GIT_ASKPASS"] = "/usr/bin/false"
        environment["GIT_PAGER"] = "cat"; environment["LC_ALL"] = "C"; environment["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        for (key, value) in extra { environment[key] = value }
        let result = try ReviewProcess.run(ReviewRepository.gitPath, ["-C", folder] + arguments, environment: environment, timeout: timeout, outputLimit: 64 * 1024 * 1024)
        let command = arguments.first { !$0.hasPrefix("-") && !$0.contains("=") } ?? "git"
        if result.timedOut { throw YmuxError.message("git \(command) didn't finish within \(Int(timeout)) seconds") }
        guard result.status == 0 else {
            let text = String(decoding: result.errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw YmuxError.message("git \(command): " + (text.isEmpty ? "exit status \(result.status)" : String(text.prefix(1000))))
        }
        return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func toplevel(_ path: String) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return (try? run(path, ["rev-parse", "--show-toplevel"], timeout: 15)).flatMap { $0.isEmpty ? nil : $0 }
    }
    static func originURL(_ path: String) -> String? {
        (try? run(path, ["remote", "get-url", "origin"], timeout: 15)).flatMap { $0.isEmpty ? nil : $0 }
    }
    static func remoteURL(_ path: String) -> String? {
        if let origin = originURL(path) { return origin }
        guard let first = (try? run(path, ["remote"], timeout: 15))?.split(separator: "\n").first else { return nil }
        return try? run(path, ["remote", "get-url", String(first)], timeout: 15)
    }
    /// `host/owner/repo` for any of git's URL spellings, to match clones of one repository.
    static func normalized(_ url: String) -> String {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["https://", "http://", "ssh://", "git://", "file://"] where text.hasPrefix(scheme) { text.removeFirst(scheme.count) }
        if let at = text.firstIndex(of: "@"), at < (text.firstIndex(of: "/") ?? text.endIndex) { text = String(text[text.index(after: at)...]) }
        if !text.hasPrefix("/"), let colon = text.firstIndex(of: ":"), colon < (text.firstIndex(of: "/") ?? text.endIndex) { text.replaceSubrange(colon...colon, with: "/") }
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix(".git") { text.removeLast(4) }
        return text
    }
    static func sameRepository(_ a: String, _ b: String) -> Bool { !a.isEmpty && normalized(a) == normalized(b) }

    /// Changed and ignored files, as the preflight lists them.
    static func status(_ path: String) throws -> (uncommitted: Int, ignored: [String]) {
        let output = try run(path, ["status", "--porcelain=v1", "-z", "--ignored=matching", "--untracked-files=normal"], environment: noLazyFetch, timeout: 60)
        var uncommitted = 0, ignored: [String] = []
        var entries = output.split(separator: "\0", omittingEmptySubsequences: true).makeIterator()
        while let entry = entries.next() {
            if entry.hasPrefix("!! ") { ignored.append(String(entry.dropFirst(3))); continue }
            uncommitted += 1
            if entry.hasPrefix("R") || entry.hasPrefix("C") { _ = entries.next() }  // the rename's source
        }
        return (uncommitted, ignored)
    }
    static func inspect(_ path: String) -> HostAPI.MovePreflight.Checkout {
        guard let top = toplevel(path) else { return .init(path: path, repository: "", problem: "Not a git checkout on this host") }
        let origin = originURL(top)
        let repository = origin ?? remoteURL(top) ?? ""
        do {
            let status = try status(top)
            let branch = try? run(top, ["symbolic-ref", "-q", "--short", "HEAD"], timeout: 15)
            return .init(path: top, repository: repository, branch: branch.flatMap { $0.isEmpty ? nil : $0 }, uncommitted: status.uncommitted,
                         ignored: Array(status.ignored.prefix(20)), ignoredCount: status.ignored.count, hasOrigin: origin != nil,
                         partialClone: isPartialClone(top), hasBundleBase: bundleBase(top, hasOrigin: origin != nil) != nil)
        } catch { return .init(path: top, repository: repository, problem: error.localizedDescription) }
    }

    static func isPartialClone(_ path: String) -> Bool {
        ["remote.origin.partialclonefilter", "extensions.partialclone"].contains { key in
            (try? run(path, ["config", "--get", key], timeout: 15)) != nil
        } || ((try? run(path, ["config", "--type=bool", "--get-regexp", "^remote\\..*\\.promisor$"], timeout: 15)) ?? "")
            .split(separator: "\n").contains { $0.hasSuffix(" true") }
    }

    static func bundleBlocker(path: String, partial: Bool, full: Bool, hasBase: Bool) -> String? {
        if full, partial {
            return "The source checkout at \(path) is a partial clone. The target needs a full Git bundle. Set up a matching clone or origin access on the target, or use a full clone on the source."
        }
        if !full, !hasBase {
            return "The source checkout at \(path) has no common commit with its local remote-tracking refs. Push the branch or update those refs on the source before moving."
        }
        return nil
    }

    /// The path with every symbolic link resolved, as git reports it (`realpath`; Foundation's
    /// `resolvingSymlinksInPath` drops `/private` again).
    public static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
    public static let identity = ["GIT_AUTHOR_NAME": "ymux", "GIT_AUTHOR_EMAIL": "ymux@localhost", "GIT_COMMITTER_NAME": "ymux", "GIT_COMMITTER_EMAIL": "ymux@localhost"]

    /// Packs a checkout: the WIP commit (made with a separate index, so the checkout's own
    /// index and files stay as they are), the handover branch, and the bundle.
    static func pack(_ path: String, moveID: String, title: String, full: Bool, bundle: URL, scratch: URL) throws -> Packed {
        guard let top = toplevel(path) else { throw YmuxError.message("\(path) isn't a git checkout") }
        let head = try run(top, ["rev-parse", "HEAD"])
        let origin = originURL(top)
        let repository = origin ?? remoteURL(top) ?? ""
        let partial = isPartialClone(top)
        let base = full ? nil : bundleBase(top, hasOrigin: origin != nil)
        if let blocker = bundleBlocker(path: top, partial: partial, full: full, hasBase: base != nil) { throw YmuxError.message(blocker) }

        let branch = (try? run(top, ["symbolic-ref", "-q", "--short", "HEAD"])).flatMap { $0.isEmpty ? nil : $0 }
        let status = try status(top)
        let handover = "ymux/handover/" + String(moveID.prefix(8)).lowercased()
        var packed = Packed(sourcePath: top, repository: repository, hasOrigin: origin != nil, branch: branch, head: head, handoverBranch: handover,
                            full: full, uncommitted: status.uncommitted, ignored: Array(status.ignored.prefix(20)), ignoredCount: status.ignored.count)
        if status.uncommitted > 0 {
            let index = scratch.appendingPathComponent("index-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: index) }
            let env = noLazyFetch.merging(["GIT_INDEX_FILE": index.path]) { _, value in value }
            _ = try run(top, ["read-tree", "HEAD"], environment: env)
            _ = try run(top, ["add", "-A"], environment: env, timeout: 300)
            let tree = try run(top, ["write-tree"], environment: env)
            let headTree = try run(top, ["rev-parse", "HEAD^{tree}"])
            if tree != headTree {
                packed.wip = try run(top, ["commit-tree", tree, "-p", head, "-m", "ymux: uncommitted changes of “\(title)” (move \(moveID.prefix(8)))"], environment: identity)
            }
        }
        if base == head, packed.wip == nil { return packed }
        _ = try run(top, ["branch", "-f", handover, packed.wip ?? head])
        try createBundle(top, at: bundle, ref: "refs/heads/" + handover, base: base)
        packed.bundle = bundle.path
        return packed
    }

    // Older Git versions ignore GIT_NO_LAZY_FETCH. An empty protocol allowlist also
    // prevents their promisor fetch subprocesses from contacting any remote.
    static let noLazyFetch = ["GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""]
    static func createBundle(_ path: String, at bundle: URL, ref: String, base: String?) throws {
        let exclude = base.map { ["^" + $0] } ?? []
        _ = try run(path, ["bundle", "create", bundle.path, ref] + exclude, environment: noLazyFetch, timeout: 600)
    }

    private static func bundleBase(_ top: String, hasOrigin: Bool) -> String? {
        let env = noLazyFetch
        let headOnOrigin = try? run(top, ["for-each-ref", "--count=1", "--contains=HEAD", "refs/remotes/origin/"], environment: env, timeout: 15)
        if let headOnOrigin, !headOnOrigin.isEmpty { return try? run(top, ["rev-parse", "HEAD"], environment: env, timeout: 15) }
        let upstream = try? run(top, ["rev-parse", "--symbolic-full-name", "@{upstream}"], environment: env, timeout: 15)
        let preferred = upstream.flatMap { !hasOrigin || $0.hasPrefix("refs/remotes/origin/") ? $0 : nil } ?? "refs/remotes/origin/HEAD"
        if let base = try? run(top, ["merge-base", "HEAD", preferred], environment: env, timeout: 15), !base.isEmpty { return base }
        guard let refs = try? run(top, ["for-each-ref", "--format=%(objectname)", "refs/remotes/origin/"], environment: env, timeout: 15),
              !refs.isEmpty else { return nil }
        return try? run(top, ["merge-base", "HEAD"] + refs.split(separator: "\n").map(String.init), environment: env, timeout: 15)
    }

    /// A clone of `repository` under one of `roots` (three levels down at most), or nil.
    static func findRepository(_ repository: String, roots: [String]) -> String? {
        guard !repository.isEmpty else { return nil }
        let fm = FileManager.default
        var visited = 0
        func search(_ folder: URL, depth: Int) -> String? {
            guard depth <= 3, visited < 3000 else { return nil }
            visited += 1
            if fm.fileExists(atPath: folder.appendingPathComponent(".git").path) {
                return remoteURL(folder.path).map { sameRepository($0, repository) ? folder.path : nil } ?? nil
            }
            guard let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return nil }
            for child in children where (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if let found = search(child, depth: depth + 1) { return found }
            }
            return nil
        }
        for root in roots { if let found = search(URL(fileURLWithPath: root), depth: 0) { return found } }
        return nil
    }

    /// Makes the checkout on the target, with the WIP commit back as uncommitted changes: a
    /// worktree of the clone found here (the handover branch fetched from the bundle) on the
    /// original branch name when it's free, or, with no clone here, a clone of a full bundle at
    /// the checkout's own place.
    static func restore(_ packed: Packed, bundle: URL?, at wanted: String, repository found: String?, moveID: String, environment: [String: String] = [:]) throws -> (path: String, repository: String, notes: [String]) {
        let fm = FileManager.default
        var notes: [String] = []
        guard let repository = found else {
            // No clone here: the moved history becomes one, at the checkout's own place.
            guard let bundle, packed.full else { throw YmuxError.message("This host has no clone of \(packed.repository.isEmpty ? packed.sourcePath : packed.repository)") }
            var path = wanted
            if fm.fileExists(atPath: path) { path += "-moved-" + String(moveID.prefix(8)).lowercased() }
            try fm.createDirectory(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path, withIntermediateDirectories: true)
            _ = try run(URL(fileURLWithPath: path).deletingLastPathComponent().path, ["clone", "-q", "--no-checkout", bundle.path, path], timeout: 600)
            if !packed.repository.isEmpty { _ = try run(path, ["remote", "set-url", "origin", packed.repository]) }
            if let branch = packed.branch { _ = try run(path, ["checkout", "-q", "-b", branch, packed.head], timeout: 300) }
            else { _ = try run(path, ["checkout", "-q", "--detach", packed.head], timeout: 300) }
            if let wip = packed.wip {
                _ = try run(path, ["read-tree", "-m", "-u", "HEAD", wip], timeout: 300)
                _ = try run(path, ["reset", "-q"], timeout: 300)
            }
            notes.append("This host had no clone of \(packed.repository.isEmpty ? "the repository" : packed.repository), so ymux made one at \(path) from the moved history" + (packed.repository.isEmpty ? "." : ", with origin set to it."))
            if path != wanted { notes.append("\(wanted) already existed here, so the moved checkout is at \(path).") }
            return (path, path, notes)
        }
        if let bundle {
            if (try? run(repository, ["bundle", "verify", bundle.path], timeout: 120)) == nil {
                _ = try? run(repository, ["fetch", "origin"], environment: environment, timeout: 300)
                do { _ = try run(repository, ["bundle", "verify", bundle.path], timeout: 120) }
                catch { throw YmuxError.message("The clone at \(repository) lacks commits the moved branch builds on, and fetching origin didn't bring them: \(error.localizedDescription)") }
            }
            _ = try run(repository, ["fetch", "--no-tags", bundle.path, "+refs/heads/\(packed.handoverBranch):refs/heads/\(packed.handoverBranch)"], timeout: 600)
        } else if (try? run(repository, ["cat-file", "-e", packed.head + "^{commit}"])) == nil {
            _ = try? run(repository, ["fetch", "origin"], environment: environment, timeout: 300)
            _ = try run(repository, ["cat-file", "-e", packed.head + "^{commit}"])
        }
        var path = wanted
        if fm.fileExists(atPath: path) { path += "-moved-" + String(moveID.prefix(8)).lowercased() }
        try fm.createDirectory(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path, withIntermediateDirectories: true)
        if let branch = packed.branch {
            let taken = (try? run(repository, ["show-ref", "--verify", "--quiet", "refs/heads/" + branch])) != nil
            let name = taken ? branch + "-moved-" + String(moveID.prefix(8)).lowercased() : branch
            _ = try run(repository, ["worktree", "add", "-b", name, path, packed.head], timeout: 300)
            if taken { notes.append("Branch \(branch) already exists in \(repository), so the moved checkout is on \(name).") }
        } else {
            _ = try run(repository, ["worktree", "add", "--detach", path, packed.head], timeout: 300)
        }
        if let wip = packed.wip {
            _ = try run(path, ["read-tree", "-m", "-u", "HEAD", wip], timeout: 300)
            _ = try run(path, ["reset", "-q"], timeout: 300)
        }
        if path != wanted { notes.append("\(wanted) already existed here, so the moved checkout is at \(path).") }
        return (path, repository, notes)
    }
}
