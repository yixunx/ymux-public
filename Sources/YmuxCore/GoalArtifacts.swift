import Foundation
import YmuxProtocol

public struct GoalArtifact: Codable, Identifiable, Equatable {
    /// The Artifacts tab's sections, in display order (#171).
    public enum Kind: CaseIterable { case app, worktree, pullRequest, link, note, file }
    public var kind: Kind {
        if appSnapshot != nil { return .app }
        if worktree != nil { return .worktree }
        if pullRequest != nil { return .pullRequest }
        if destination?.isFileURL == true { return .file }
        return destination?.scheme == "obsidian" ? .note : .link
    }
    /// Pinned entries lead the tab, including finished pins. Ties use saved list order,
    /// newest entry first, as the other artifact sections do.
    public static func pinned(_ artifacts: [GoalArtifact]) -> [GoalArtifact] {
        let pinned = artifacts.enumerated().compactMap { index, artifact -> (index: Int, artifact: GoalArtifact, date: Date)? in
            guard let date = artifact.pinnedAt else { return nil }
            return (index, artifact, date)
        }
        return pinned.sorted { $0.date == $1.date ? $0.index > $1.index : $0.date > $1.date }.map(\.artifact)
    }
    /// The Artifacts tab's non-empty sections (#171). Each lists its newest
    /// entries first: by the time they were added, else (older data) the time
    /// they last changed; entries with neither come last, newest recorded first.
    public static func sections(_ artifacts: [GoalArtifact]) -> [(kind: Kind, artifacts: [GoalArtifact])] {
        let ordered = artifacts.enumerated().sorted { a, b in
            switch (a.element.addedAt ?? a.element.updatedAt, b.element.addedAt ?? b.element.updatedAt) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset > b.offset
            }
        }.map(\.element)
        return Kind.allCases.compactMap { kind in
            let items = ordered.filter { $0.kind == kind }
            return items.isEmpty ? nil : (kind, items)
        }
    }
    /// The entries still current (#316): what the Artifacts tab's label counts and the
    /// Goal → Artifacts menu lists. Finished ones are out of the way in the tab's Finished section.
    public static func current(_ artifacts: [GoalArtifact]?) -> [GoalArtifact] { (artifacts ?? []).filter { !$0.isFinished } }
    /// The Artifacts tab's label: "Artifacts (N)" for N current entries, plain "Artifacts" with none.
    public static func tabTitle(_ artifacts: [GoalArtifact]?) -> String {
        let count = current(artifacts).count
        return count > 0 ? "Artifacts (\(count))" : "Artifacts"
    }
    /// The Artifacts tab's collapsed Finished section (#316): finished entries, most recently finished first.
    public static func finished(_ artifacts: [GoalArtifact]) -> [GoalArtifact] {
        artifacts.enumerated().filter { $0.element.isFinished }.sorted { a, b in
            a.element.finishedAt != b.element.finishedAt ? a.element.finishedAt! > b.element.finishedAt! : a.offset > b.offset
        }.map(\.element)
    }
    /// The Artifacts tab's ⌘F filter (#169): every word of `query` must appear,
    /// ignoring case and accents, in the name, link or path, or description.
    public func matches(_ query: String) -> Bool {
        let fold = { (text: String) in text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX")) }
        let words = query.split(whereSeparator: \.isWhitespace).map { fold(String($0)) }
        let text = fold([title, displayLink ?? "", url.removingPercentEncoding ?? url, detail ?? ""].joined(separator: "\n"))
        return words.allSatisfy(text.contains)
    }
    public var title: String
    /// The link, or for a worktree the folder's file URL (which `destination` never opens).
    public var url: String
    /// Optional; older artifacts have none.
    public var detail: String?
    /// When this entry was added or last changed. Older artifacts have none.
    public var updatedAt: Date?
    /// Absolute path of a linked git worktree; nil for links.
    public var worktree: String?
    /// Source on the owning host, and the goal-relative snapshot. The URL is an opaque
    /// identifier so an old client never opens the source outside the app sandbox.
    public var appSource: String?
    public var appSnapshot: String?
    public var appBlock: InlineApp.Block? {
        guard let appSource, let appSnapshot else { return nil }
        return InlineApp.Block(path: appSource, title: title, snapshot: appSnapshot)
    }
    /// When this entry was first added (#171); kept through later changes. Older artifacts have none.
    public var addedAt: Date?
    /// When an agent (`finish_artifacts`) or the user (Mark as Finished) marked this
    /// entry finished (#316); nil while it is current. Finished entries stay on the
    /// goal, in the Artifacts tab's collapsed Finished section, and goal reads leave
    /// them out unless asked. Sending the entry again keeps it finished.
    public var finishedAt: Date?
    /// When the user or an agent pinned this entry. Nil in older goal data.
    public var pinnedAt: Date?
    public var isPinned: Bool { pinnedAt != nil }
    public var isFinished: Bool { finishedAt != nil }
    /// The GitHub or GitHub Enterprise pull request this link points to.
    public var pullRequest: PullRequest? { worktree == nil ? destination.flatMap(PullRequest.init) : nil }
    public var id: String { url }
    /// The host API uses the saved URL as the ID. The same worktree may have been
    /// saved without the trailing slash when its directory was missing (#486).
    func hasSameTarget(as other: Self) -> Bool {
        id == other.id || (appSource != nil && appSource == other.appSource) || (worktree != nil && worktree == other.worktree)
    }

    public init(title: String, url: String, detail: String? = nil, updatedAt: Date? = nil) { self.title = title; self.url = url; self.detail = detail; self.updatedAt = updatedAt }
    public init(title: String, worktree path: String, detail: String? = nil, updatedAt: Date? = nil) {
        self.init(title: title, url: URL(fileURLWithPath: path, isDirectory: true).absoluteString, detail: detail, updatedAt: updatedAt); worktree = path
    }

    /// Revalidate persisted links too; goal data never opens arbitrary application commands.
    public var destination: URL? { appSnapshot == nil && worktree == nil ? Self.validatedURL(url) : nil }
    /// Readable link shown beside the title so the kind of destination is visible before opening it.
    public var displayLink: String? {
        if let appSource { return appSource }
        if let worktree { return worktree }
        guard let url = destination, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if let note = obsidianNote { return "Obsidian · " + note.vault + "/" + note.file }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        return (parts.host ?? "") + path + (parts.query.map { "?" + $0 } ?? "")
    }
    /// An Obsidian link's vault name and file within it.
    private var obsidianNote: (vault: String, file: String)? {
        guard let url = destination, url.scheme?.lowercased() == "obsidian", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard let vault = items["vault"], let file = items["file"] else { return nil }
        return (vault, file)
    }
    /// The link the Artifacts tab's Copy Link puts on the clipboard (#183); nil for a worktree.
    public var copyableLink: String? { appSnapshot == nil && worktree == nil ? destination?.absoluteString ?? url : nil }
    /// The path Copy Path puts on the clipboard (#183): a worktree's folder, or an
    /// Obsidian note's file in the vault of that name among `vaults` (vault folders,
    /// as `obsidianVaults()` reads them). Nil when the note's file isn't found.
    public func filePath(vaults: [String]) -> String? {
        if let worktree { return worktree }
        if let destination, destination.isFileURL { return destination.path }
        guard let note = obsidianNote else { return nil }
        for vault in vaults {
            let root = URL(fileURLWithPath: vault).standardizedFileURL
            guard root.lastPathComponent == note.vault else { continue }
            // Obsidian links may leave out a note's .md extension.
            for name in [note.file, note.file + ".md"] {
                let file = root.appendingPathComponent(name).standardizedFileURL
                var isDirectory: ObjCBool = false
                if file.path.hasPrefix(root.path + "/"), FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue { return file.path }
            }
        }
        return nil
    }
    /// The vault folders listed in Obsidian's own settings; empty when Obsidian isn't set up.
    public static func obsidianVaults(settings: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/obsidian/obsidian.json")) -> [String] {
        guard let data = try? Data(contentsOf: settings), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let vaults = object["vaults"] as? [String: Any] else { return [] }
        return vaults.values.compactMap { ($0 as? [String: Any])?["path"] as? String }.sorted()
    }
    public static func validatedURL(_ text: String) -> URL? {
        guard !text.isEmpty, text.count <= 4096, !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let parts = URLComponents(string: text), let url = parts.url, parts.user == nil, parts.password == nil else { return nil }
        switch parts.scheme?.lowercased() {
        case "http", "https": return parts.host?.isEmpty == false ? url : nil
        case "obsidian":
            guard parts.host == "open", parts.path.isEmpty, parts.port == nil else { return nil }
            let items = parts.queryItems ?? []
            guard items.count == 2, Set(items.map(\.name)) == ["vault", "file"], items.allSatisfy({ $0.value?.isEmpty == false }) else { return nil }
            return url
        // Opened only through `LocalFileLink`, which never runs what it points at.
        case "file":
            guard (parts.host ?? "").isEmpty, parts.port == nil, parts.path.hasPrefix("/"), parts.query == nil, parts.fragment == nil else { return nil }
            return url
        default: return nil
        }
    }
    /// Parses an agent's replacement list. An entry that matches a previous one
    /// keeps its description when it omits the key, and keeps its update time
    /// unless its name or description changed.
    /// There is no limit on the number of entries (#170).
    /// The list replaces the current entries only (#316): goal reads leave finished
    /// entries out, so a finished entry the list doesn't name is kept after it, and
    /// one it names stays finished.
    public static func parse(_ entries: [Object], previous: [Self] = [], now: Date = Date(), resolveApp: ((String) throws -> InlineApp.Block)? = nil) throws -> [Self] {
        var seen: Set<String> = [], sources: Set<String> = []
        let items = try entries.map { entry in
            let item = try parseEntry(entry, previous: previous, now: now, resolveApp: resolveApp)
            guard seen.insert(item.id).inserted, item.appSource.map({ sources.insert($0).inserted }) ?? true else { throw YmuxError.message("Keep one artifact per URL, app or worktree; combine duplicate entries") }
            return item
        }
        return items + previous.filter { $0.isFinished && !seen.contains($0.id) }
    }
    /// Marks the entries named by URL or worktree path (as `remove` names them)
    /// finished or current again (#316). An entry already in that state keeps its
    /// time. Returns the names that match no entry, which are otherwise ignored.
    public static func setFinished(_ finish: [String], unfinish: [String], in artifacts: inout [Self], now: Date = Date()) throws -> [String] {
        try setMarked(finish, clear: unfinish, key: \.finishedAt, field: "finish_artifacts", opposite: "unfinish_artifacts", in: &artifacts, now: now)
    }
    static func setPinned(_ pin: [String], unpin: [String], in artifacts: inout [Self], now: Date) throws {
        try setMarked(pin, clear: unpin, key: \.pinnedAt, field: "pin_artifacts", opposite: "unpin_artifacts", in: &artifacts, now: now)
    }
    @discardableResult
    private static func setMarked(_ mark: [String], clear: [String], key: WritableKeyPath<Self, Date?>, field: String, opposite: String, in artifacts: inout [Self], now: Date) throws -> [String] {
        var unmatched: [String] = []
        func matchingIDs(_ names: [String]) -> Set<String> {
            var ids: Set<String> = []
            for name in names.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !name.isEmpty {
                let matches = artifacts.filter { $0.isNamed(by: name) }
                if matches.isEmpty, !unmatched.contains(name) { unmatched.append(name) }
                ids.formUnion(matches.map(\.id))
            }
            return ids
        }
        let marked = matchingIDs(mark), cleared = matchingIDs(clear)
        guard marked.isDisjoint(with: cleared) else {
            throw YmuxError.message("An artifact can't be in both \(field) and \(opposite): " + marked.intersection(cleared).sorted().joined(separator: ", "))
        }
        for index in artifacts.indices {
            if marked.contains(artifacts[index].id), artifacts[index][keyPath: key] == nil { artifacts[index][keyPath: key] = now }
            if cleared.contains(artifacts[index].id) { artifacts[index][keyPath: key] = nil }
        }
        return unmatched
    }
    /// What an update did to the list (#315): the entries it added or changed, in
    /// list order, and the URLs or worktree paths of the entries it removed.
    public static func changes(from before: [Self], to after: [Self]) -> (changed: [Self], removed: [String]) {
        let old = Dictionary(before.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = Set(after.map(\.id))
        return (after.filter { old[$0.id] != $0 }, before.filter { !kept.contains($0.id) }.map { $0.appSource ?? $0.worktree ?? $0.url })
    }
    /// Applies an agent's incremental change (#170): `remove` drops the entries
    /// named by URL or worktree path (names not in the list are ignored), then
    /// each `add` entry replaces the entry with the same URL or worktree in its
    /// place, or is appended. Descriptions and update times follow `parse`.
    public static func apply(add: [Object], remove: [String], to current: [Self], now: Date = Date(), resolveApp: ((String) throws -> InlineApp.Block)? = nil) throws -> [Self] {
        var result = current.filter { artifact in !remove.contains { artifact.isNamed(by: $0) } }
        var seen: Set<String> = []
        for entry in add {
            let item = try parseEntry(entry, previous: result, now: now, resolveApp: resolveApp)
            guard seen.insert(item.id).inserted else { throw YmuxError.message("Keep one artifact per URL, app or worktree in add_artifacts; combine duplicate entries") }
            if let index = result.firstIndex(where: { $0.id == item.id }) { result[index] = item } else { result.append(item) }
        }
        return result
    }
    /// Whether `reference` is this entry's URL or worktree path, as ymux_read_goal shows it.
    func isNamed(by reference: String) -> Bool {
        let reference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reference.isEmpty else { return false }
        if let appSource { return reference == appSource || reference == appSnapshot || reference == id }
        if let worktree {
            return reference == worktree || reference == url || reference + "/" == url || reference == url + "/"
                || (reference.hasPrefix("/") && URL(fileURLWithPath: reference, isDirectory: true).standardizedFileURL.path == worktree)
        }
        return reference == url || Self.validatedURL(reference)?.absoluteString == url
    }
    private static func parseEntry(_ entry: Object, previous: [Self], now: Date, resolveApp: ((String) throws -> InlineApp.Block)?) throws -> Self {
        let title = string(entry["title"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let link = string(entry["url"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let path = string(entry["path"]), worktree = string(entry["worktree"])
        var item: Self
        if let app = entry["app"] {
            guard let app = app as? String, !app.isEmpty, entry["url"] == nil, entry["path"] == nil, entry["worktree"] == nil, let resolveApp else {
                throw YmuxError.message("Each artifact needs exactly one url, path, worktree or app on this goal")
            }
            let block = try resolveApp(app)
            item = Self(title: try checkedTitle(title), url: "ymux-app:" + UUID().uuidString)
            item.appSource = block.path
            item.appSnapshot = block.snapshot
        } else {
            item = try make(title: title, url: link, path: path, worktree: worktree, detail: nil, known: previous.contains { $0.url == link })
        }
        let old = previous.first { $0.hasSameTarget(as: item) }
        if let old, item.worktree != nil || item.appSnapshot != nil { item.url = old.url }
        if entry["description"] != nil { item.detail = try detail(entry["description"]) } else { item.detail = old?.detail }
        item.updatedAt = old.map { $0.title == item.title && $0.detail == item.detail && $0.appSnapshot == item.appSnapshot ? $0.updatedAt : now } ?? now
        item.addedAt = old.map { $0.addedAt ?? $0.updatedAt } ?? now
        item.finishedAt = old?.finishedAt
        item.pinnedAt = old?.pinnedAt
        return item
    }
    /// Validates one entry: a title and exactly one HTTP(S)/obsidian/file URL, local file path, or linked worktree path.
    public static func make(title: String, url link: String, path: String = "", worktree: String = "", detail text: String?, updatedAt: Date? = nil, known: Bool = false) throws -> Self {
        let title = try checkedTitle(title)
        let link = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [link, path, worktree].filter({ !$0.isEmpty }).count == 1 else { throw YmuxError.message("Each artifact needs exactly one url, path, worktree or app") }
        let detail = try Self.detail(text)
        if !worktree.isEmpty { return Self(title: title, worktree: try GitWorktree.validated(worktree), detail: detail, updatedAt: updatedAt) }
        let destination: URL
        if !path.isEmpty { destination = try localFileURL(path) }
        else {
            guard let valid = validatedURL(link) else { throw YmuxError.message("Artifacts need an HTTP(S) URL, a local file path or obsidian://open with vault and file; other app commands and credential-bearing URLs are not supported") }
            // A file link is checked like a path, unless it's an entry sent back after its file went away.
            destination = valid.isFileURL && !known ? try localFileURL(valid.path) : valid
        }
        return Self(title: title, url: destination.absoluteString, detail: detail, updatedAt: updatedAt)
    }
    static func checkedTitle(_ title: String) throws -> String {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 200 else { throw YmuxError.message("Each artifact needs a title of 1–200 characters") }
        return title
    }
    static func detail(_ value: Any?) throws -> String? {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 2000 else { throw YmuxError.message("Artifact descriptions are limited to 2000 characters") }
        return text.isEmpty ? nil : text
    }
    /// The entry as ymux_read_goal reports it, in the form ymux_update_goal accepts back.
    public var info: Object {
        var info: Object = ["title": title]
        if let appSource { info["app"] = appSource; info["snapshot"] = appSnapshot; info["id"] = id }
        else if let worktree { info["worktree"] = worktree } else { info["url"] = url }
        if let detail { info["description"] = detail }
        if let updatedAt { info["updated_at"] = HostISO8601().string(from: updatedAt) }
        if let finishedAt { info["finished_at"] = HostISO8601().string(from: finishedAt) }
        if let pinnedAt { info["pinned_at"] = HostISO8601().string(from: pinnedAt) }
        return info
    }
    /// The entry as goal reads list it by default (#180): a long description is
    /// shortened under another key, so sending the entry back keeps the saved one.
    public var summaryInfo: Object {
        var info = self.info
        if let detail, detail.count > 300 {
            info["description"] = nil
            info["description_preview"] = String(detail.prefix(200)) + "…"
            info["description_characters"] = detail.count
        }
        return info
    }
    /// Only files inside a vault use Obsidian. Folders always keep a file URL.
    static func localFileURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), path.count <= 4096 else { throw YmuxError.message("Use an absolute path to an existing file or folder") }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) else { throw YmuxError.message("The artifact file or folder does not exist") }
        if isDirectory.boolValue { return file }
        var ancestor = file.deletingLastPathComponent()
        while ancestor.path != "/" {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".obsidian").path, isDirectory: &directory), directory.boolValue {
                var components = URLComponents(); components.scheme = "obsidian"; components.host = "open"
                let relative = file.pathComponents.dropFirst(ancestor.pathComponents.count).joined(separator: "/")
                components.queryItems = [URLQueryItem(name: "vault", value: ancestor.lastPathComponent), URLQueryItem(name: "file", value: relative)]
                guard let url = components.url, validatedURL(url.absoluteString) != nil else { break }
                return url
            }
            ancestor.deleteLastPathComponent()
        }
        return file
    }
}

/// Linked git worktrees (made with `git worktree add`) registered as artifacts.
public enum GitWorktree {
    /// The standardized path of an existing linked worktree, whose `.git` is a file
    /// pointing into its repository. Main checkouts are refused, so removing a
    /// worktree artifact can never delete a repository.
    public static func validated(_ path: String) throws -> String {
        guard path.hasPrefix("/"), path.count <= 4096, !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw YmuxError.message("Use the absolute path of a linked git worktree")
        }
        let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else { throw YmuxError.message("The worktree folder does not exist") }
        guard isLinked(folder) else { throw YmuxError.message("This folder is not a linked git worktree (one made with git worktree add); main checkouts can't be artifacts") }
        return folder
    }
    static func isLinked(_ folder: String) -> Bool {
        var isDirectory: ObjCBool = false
        let marker = folder + "/.git"
        guard FileManager.default.fileExists(atPath: marker, isDirectory: &isDirectory), !isDirectory.boolValue,
              let text = try? String(contentsOfFile: marker, encoding: .utf8) else { return false }
        return text.hasPrefix("gitdir:")
    }
    /// Deletes the worktree's folder, including uncommitted changes, with
    /// `git worktree remove --force` so its repository forgets it too. The
    /// branch is kept. A folder that's already gone is not an error.
    public static func remove(_ path: String) throws {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let folder = try validated(path)
        let common = try git(["-C", folder, "rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard common.hasPrefix("/") else { throw YmuxError.message("Couldn't find this worktree's repository") }
        _ = try git(["--git-dir=" + common, "worktree", "remove", "--force", folder])
        if FileManager.default.fileExists(atPath: folder) { throw YmuxError.message("git removed the worktree but its folder is still there: " + folder) }
    }
    private static func git(_ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git"); process.arguments = arguments
        process.standardOutput = output; process.standardError = errors; process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(), message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw YmuxError.message(text.isEmpty ? "git exited with status \(process.terminationStatus)" : text)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
