import Foundation

/// Inline apps (#356) let the user explore information or give input in a sandboxed HTML app.
/// The agent writes a self-contained `.html` file and puts a fenced
/// `ymux-app` block in a saved reply (a goal's `ledger_message`, or the goal manager's or quick
/// chat's final answer):
///
/// ```ymux-app
/// {"path":"/abs/path/app.html","title":"Archive candidates","height":420}
/// ```
///
/// The host that owns the discussion copies the file into the discussion's assets when it saves
/// the entry and writes the copy's path into the block (`snapshot`), so every later open uses
/// the copy, also on the phone and on another Mac. The app's saved state lives next to the copy
/// (`statePath`). This file is the part every platform shares: finding the blocks, rewriting
/// them, the limits, and the message a confirmed `sendMessage` posts. docs/inline-apps.md is the
/// contract for agents; docs/architecture.md, "Inline apps", has the data flow and the sandbox.
public enum InlineApp {
    /// The fence's info string.
    public static let language = "ymux-app"
    /// The info string of the JSON block a confirmed `sendMessage` appends to the user's reply.
    public static let resultLanguage = "ymux-app-result"
    /// The largest app file ymux copies: 10 MiB.
    public static let maximumHTMLBytes = 10 * 1024 * 1024
    /// The largest state an app can save, as UTF-8 JSON: 256 KiB.
    public static let maximumStateBytes = 256 * 1024
    /// Apps one entry can show; later blocks get an error instead.
    public static let maximumAppsPerEntry = 4
    /// Apps running at once on one device; the others show Run.
    public static let maximumRunning = 3
    /// The app's height in points when the block doesn't give one, and the range it's kept in.
    public static let defaultHeight = 420
    public static let heights = 120...1600
    /// The largest reply a goal discussion, the goal manager or quick chat takes.
    public static let maximumMessageCharacters = 32000
    /// And at most this many UTF-8 bytes, so combining marks can't make a "32,000-character" reply megabytes long.
    public static let maximumMessageBytes = 128 * 1024
    /// What `window.ymux` has (YmuxInlineApps' bridge). The agents' guide (`ymux_guide`, #394)
    /// names each one; YmuxInlineAppsTests checks the page gets exactly these.
    public static let bridgeMembers: Set<String> = ["version", "title", "ready", "state", "theme", "setState", "sendMessage", "openLink", "onThemeChange"]
    /// The CSS variables the page's `:root` gets from the theme, in the bridge's order.
    public static let themeVariables = ["--ymux-background", "--ymux-text", "--ymux-secondary-text", "--ymux-accent", "--ymux-border", "--ymux-font", "--ymux-mono-font", "--ymux-font-size"]
    /// The snapshot's and the state's file names inside their folder, `assets/<namespace>/<UUID>/`.
    public static let snapshotName = "app.html", stateName = "state.json"

    /// A block's JSON. `path`, `title`, `height` and `action` are the agent's; `snapshot` (the
    /// copy, an `assets/…` path in the discussion's folder), `error` (why there's no copy) and
    /// `request` are the host's, written when it saves the entry. Anything an agent writes in them
    /// is replaced.
    public struct Block: Codable, Equatable, Sendable {
        public var path: String
        public var title: String?
        public var height: Int?
        /// The request the app answers (#484): its 0-based index in the lead's `human_actions` of
        /// the call that posts the app, or in the goal's current list when the call has none.
        public var action: Int?
        public var snapshot: String?
        public var error: String?
        /// The text of the request `action` named when the host saved the entry. While the goal
        /// still has that request open, the app's Send is the reply to it.
        public var request: String?
        public init(path: String, title: String? = nil, height: Int? = nil, action: Int? = nil, snapshot: String? = nil, error: String? = nil, request: String? = nil) {
            self.path = path; self.title = title; self.height = height; self.action = action; self.snapshot = snapshot; self.error = error; self.request = request
        }
        /// The request the app's Send answers: its `request` while it's among the goal's open `requests`.
        public func openRequest(in requests: [String]) -> String? {
            request.flatMap { requests.contains($0) ? $0 : nil }
        }
        private struct ActionField: Decodable { let action: Int? }
        /// The title to show: the block's, or the file's name.
        public var displayTitle: String {
            if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return String(title.prefix(120)) }
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? "App" : name
        }
        /// The app's height, within `heights`.
        public var displayHeight: Int { min(InlineApp.heights.upperBound, max(InlineApp.heights.lowerBound, height ?? InlineApp.defaultHeight)) }
        /// The block as the agent wrote it, without the host's fields: what an edit compares.
        public var authored: Block { Block(path: path, title: title, height: height, action: action) }
        /// Compact JSON with sorted keys, as the host writes it back.
        public var json: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        }
        /// Reads a block's JSON leniently: `height` may be a fraction, unknown keys are ignored.
        /// Nil unless it's an object with a string `path`.
        public static func parse(_ json: String) -> Block? {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any], let path = object["path"] as? String else { return nil }
            let height = (object["height"] as? NSNumber).map { Int(truncating: $0) }
            // A whole number only, never `true` (an NSNumber as well), on every platform.
            let action = object["action"] == nil ? nil : (try? JSONDecoder().decode(ActionField.self, from: Data(json.utf8)))?.action
            return Block(path: path, title: object["title"] as? String, height: height, action: action, snapshot: object["snapshot"] as? String,
                         error: object["error"] as? String, request: object["request"] as? String)
        }
    }

    /// A `ymux-app` fence in an entry's Markdown: its place among the entry's apps (`index`),
    /// the lines it spans (fences included) and its JSON.
    public struct Fence: Equatable, Sendable {
        public let index: Int
        public let lines: Range<Int>
        public let json: String
        /// Nil when the JSON isn't a block.
        public var block: Block? { Block.parse(json) }
    }

    /// Part of an entry: Markdown to render as before, or an app block.
    public enum Segment: Equatable, Sendable {
        case markdown(String)
        case app(index: Int, block: Block?)
    }

    private static let languageUTF8 = Array(language.utf8)

    /// Whether `markdown` may hold a block: a cheap ASCII UTF-8 byte scan before parsing.
    public static func mayContainBlock(_ markdown: String) -> Bool {
        let needle = languageUTF8
        let needleCount = needle.count
        guard needleCount > 0 else { return false }
        var copy = markdown
        return copy.withUTF8 { bytes in
            let count = bytes.count
            guard count >= needleCount else { return false }
            let first = needle[0]
            let lastStart = count - needleCount
            var i = 0
            while i <= lastStart {
                if bytes[i] == first {
                    var j = 1
                    while j < needleCount && bytes[i + j] == needle[j] { j += 1 }
                    if j == needleCount { return true }
                }
                i += 1
            }
            return false
        }
    }

    private static func lines(_ markdown: String) -> [String] {
        markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    /// The `ymux-app` fences, in order. A fence is found as the discussion's Markdown finds code
    /// blocks (`LedgerMarkdown`): a line that starts, after spaces, with three backticks or tildes
    /// opens it, and the next line starting with the same three closes it. Only a fence whose
    /// info string is exactly `ymux-app` counts; other code blocks, and text inside them, don't.
    public static func fences(in markdown: String) -> [Fence] {
        guard mayContainBlock(markdown) else { return [] }
        return fences(lines: lines(markdown))
    }
    private static func fences(lines: [String]) -> [Fence] {
        var result: [Fence] = [], i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") else { i += 1; continue }
            let fence = String(trimmed.prefix(3)), info = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
            let start = i
            i += 1
            var body: [String] = []
            while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) { body.append(lines[i]); i += 1 }
            let end = min(lines.count, i + 1)
            if info == language { result.append(Fence(index: result.count, lines: start..<end, json: body.joined(separator: "\n"))) }
            i = end
        }
        return result
    }

    /// `markdown` cut into Markdown and app blocks, in order. Without blocks, one Markdown part.
    public static func segments(_ markdown: String) -> [Segment] {
        guard mayContainBlock(markdown) else { return [.markdown(markdown)] }
        let all = lines(markdown), found = fences(lines: all)
        guard !found.isEmpty else { return [.markdown(markdown)] }
        var result: [Segment] = [], next = 0
        for fence in found {
            if fence.lines.lowerBound > next {
                let text = all[next..<fence.lines.lowerBound].joined(separator: "\n")
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append(.markdown(text)) }
            }
            result.append(.app(index: fence.index, block: fence.block))
            next = fence.lines.upperBound
        }
        if next < all.count {
            let text = all[next...].joined(separator: "\n")
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append(.markdown(text)) }
        }
        return result
    }

    /// `markdown` with each fence's JSON replaced by what `transform` returns for it (written as
    /// `Block.json`); nil leaves that fence as it was. The rest of the text is unchanged.
    public static func rewriting(_ markdown: String, _ transform: (Fence) -> Block?) -> String {
        guard mayContainBlock(markdown) else { return markdown }
        var all = lines(markdown)
        let found = fences(lines: all)
        guard !found.isEmpty else { return markdown }
        for fence in found.reversed() {
            guard let block = transform(fence) else { continue }
            let opening = all[fence.lines.lowerBound], marker = String(opening.trimmingCharacters(in: .whitespaces).prefix(3))
            // An unclosed fence runs to the end of the entry; the rewritten one is closed.
            let last = fence.lines.upperBound - 1
            let closed = last > fence.lines.lowerBound && all[last].trimmingCharacters(in: .whitespaces).hasPrefix(marker)
            all.replaceSubrange(fence.lines, with: [opening, block.json, closed ? all[last] : marker])
        }
        return all.joined(separator: "\n")
    }

    /// Whether an entry can show apps: an agent's message or answer (`message`, `update`), the
    /// entries whose blocks the host prepares (`InlineAppFiles.prepare`). A user's entry, a goal's
    /// description or a status line can't, whatever its blocks say.
    public static func entryShowsApps(authorID: String, kind: String) -> Bool { authorID != "human" && (kind == "message" || kind == "update") }
    /// Whether `snapshot` is one of `surface`'s: a goal's are in its own namespace (`assets/<goal ID>/…`),
    /// so an entry can't name another goal's app, which may share the folder.
    public static func snapshot(_ snapshot: String, belongsTo surface: Surface) -> Bool {
        guard isSnapshotPath(snapshot) else { return false }
        guard case .goal(let id) = surface else { return true }
        return snapshot.split(separator: "/")[1].caseInsensitiveCompare(id) == .orderedSame
    }
    /// `markdown` with the host's fields (`snapshot`, `error`, `request`) taken out of its blocks:
    /// agent text that isn't prepared (a goal's new description in the discussion) can't name a copy.
    public static func strippingHostFields(_ markdown: String) -> String {
        rewriting(markdown) { fence in
            guard var block = fence.block, block.snapshot != nil || block.error != nil || block.request != nil else { return nil }
            block.snapshot = nil; block.error = nil; block.request = nil
            return block
        }
    }

    /// The snapshots the blocks in `markdown` name, valid ones only, in order and once each.
    public static func snapshots(in markdown: String) -> [String] {
        var seen = Set<String>()
        return fences(in: markdown).compactMap { $0.block?.snapshot }.filter { isSnapshotPath($0) && seen.insert($0).inserted }
    }

    /// Whether `path` is a snapshot's place: `assets/<UUID>/<UUID>/app.html`, nothing else, so a
    /// block can't point a client at another file or outside the discussion's folder.
    public static func isSnapshotPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "assets" && UUID(uuidString: String(parts[1])) != nil
            && UUID(uuidString: String(parts[2])) != nil && parts[3] == Substring(snapshotName)
    }
    /// The folder of a snapshot path, `assets/<UUID>/<UUID>`, which holds it and its state.
    public static func snapshotFolder(_ snapshot: String) -> String? {
        guard isSnapshotPath(snapshot) else { return nil }
        return String(snapshot.dropLast(snapshotName.count + 1))
    }
    /// Where the state of the app whose copy is `snapshot` is kept.
    public static func statePath(forSnapshot snapshot: String) -> String? { snapshotFolder(snapshot).map { $0 + "/" + stateName } }

    /// Whether `state` is something an app may save: JSON (any value) within `maximumStateBytes`.
    public static func validState(_ state: String) -> Bool {
        state.utf8.count <= maximumStateBytes && (try? JSONSerialization.jsonObject(with: Data(state.utf8), options: .fragmentsAllowed)) != nil
    }

    /// The user's reply that a confirmed `sendMessage` posts: the app's text, then its data as a
    /// `ymux-app-result` JSON block. Throws when the data isn't JSON or the reply would be longer
    /// than a reply can be.
    public static func resultMessage(text: String, dataJSON: String?) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var message = text
        if let dataJSON, !dataJSON.isEmpty, dataJSON != "null" {
            guard let value = try? JSONSerialization.jsonObject(with: Data(dataJSON.utf8), options: .fragmentsAllowed) else { throw InlineAppError("The app's data isn't JSON") }
            let pretty: String
            if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                pretty = String(decoding: data, as: UTF8.self)
            } else { pretty = dataJSON }
            message += (message.isEmpty ? "" : "\n\n") + "```" + resultLanguage + "\n" + pretty + "\n```"
        }
        guard !message.isEmpty else { throw InlineAppError("The app sent an empty message") }
        guard message.count <= maximumMessageCharacters, message.utf8.count <= maximumMessageBytes else {
            throw InlineAppError("The app's message is \(message.count) characters; a reply can have at most \(maximumMessageCharacters). Ask the agent to make the app send less.")
        }
        return message
    }

    /// The discussion an app is in: a goal's, the goal manager's or quick chat's.
    public enum Surface: Equatable, Hashable, Sendable {
        case goal(String), manager, quickChat
        /// The host API's spelling: the goal's ID, or "" and the surface's name.
        public var goalID: String { if case .goal(let id) = self { id } else { "" } }
        public var name: String {
            switch self { case .goal: "goal"; case .manager: "manager"; case .quickChat: "quickChat" }
        }
        public init?(goalID: String, name: String?) {
            switch name ?? "goal" {
            case "goal": guard !goalID.isEmpty else { return nil }; self = .goal(goalID)
            case "manager": self = .manager
            case "quickChat": self = .quickChat
            default: return nil
            }
        }
    }
    /// One app: its discussion, its entry and its place among the entry's apps.
    public struct Ref: Equatable, Hashable, Sendable {
        public var surface: Surface
        public var entryID: String
        public var index: Int
        public var artifactID: String?
        public init(goalID: String, artifactID: String) {
            self.init(surface: .goal(goalID), entryID: "", index: 0)
            self.artifactID = artifactID
        }
        public init(surface: Surface, entryID: String, index: Int) { self.surface = surface; self.entryID = entryID; self.index = index }
        /// A stable string for the app, for views and the page.
        public var key: String { surface.name + ":" + surface.goalID + ":" + (artifactID.map { "artifact:" + $0 } ?? (entryID + ":" + String(index))) }
    }
}

/// A refusal with the reason to show.
public struct InlineAppError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

// MARK: Host API

extension HostAPI {
    /// One app, for `app.state`: the goal (empty for the goal manager), `surface` ("goal" or
    /// "manager" or "quickChat"), the entry and the app's place in it.
    public struct AppRef: Codable, Sendable, Equatable {
        public var goalID: String; public var surface: String?; public var entryID: String; public var index: Int
        public var artifactID: String?
        public init(goalID: String, surface: String? = nil, entryID: String = "", index: Int = 0, artifactID: String? = nil) { self.goalID = goalID; self.surface = surface; self.entryID = entryID; self.index = index; self.artifactID = artifactID }
        public init(_ ref: InlineApp.Ref) { self.init(goalID: ref.surface.goalID, surface: ref.surface.name, entryID: ref.entryID, index: ref.index, artifactID: ref.artifactID) }
        public var ref: InlineApp.Ref? {
            guard let surface = InlineApp.Surface(goalID: goalID, name: surface) else { return nil }
            if let artifactID {
                guard case .goal = surface, !artifactID.isEmpty, entryID.isEmpty, index == 0 else { return nil }
                return InlineApp.Ref(goalID: goalID, artifactID: artifactID)
            }
            return InlineApp.Ref(surface: surface, entryID: entryID, index: index)
        }
    }
    /// `app.state`: the app's snapshot (read it with `goal.attachment` or `manager.attachment`)
    /// and its saved state, JSON text, or nil before the app saved any.
    public struct AppState: Codable, Sendable, Equatable {
        public var revision: Int; public var snapshot: String; public var state: String?
        public init(revision: Int, snapshot: String, state: String?) { self.revision = revision; self.snapshot = snapshot; self.state = state }
    }
    /// `app.setState`: replaces the app's state with `state` (JSON text up to 256 KiB), or clears
    /// it with nil. The last write wins; `requestID` is for the log.
    /// `snapshot` is the copy the app runs: a save for another (an app reloaded meanwhile, or a
    /// block an edit moved) is refused, so it can't land in the new app's state.
    public struct AppSetState: Codable, Sendable, Equatable {
        public var app: AppRef; public var snapshot: String; public var state: String?; public var requestID: String
        public init(app: AppRef, snapshot: String, state: String?, requestID: String) { self.app = app; self.snapshot = snapshot; self.state = state; self.requestID = requestID }
    }
    /// `app.reload`: reads the app's source file again into a new snapshot. The answer is the
    /// entry as it is now, with the new snapshot; the state starts over.
    public struct AppReload: Codable, Sendable, Equatable {
        public var app: AppRef; public var requestID: String
        public init(app: AppRef, requestID: String) { self.app = app; self.requestID = requestID }
    }
    public struct AppReloaded: Codable, Sendable, Equatable {
        public var revision: Int; public var entry: Entry?
        public var snapshot: String?
        public init(revision: Int, entry: Entry?, snapshot: String? = nil) { self.revision = revision; self.entry = entry; self.snapshot = snapshot }
    }
}
