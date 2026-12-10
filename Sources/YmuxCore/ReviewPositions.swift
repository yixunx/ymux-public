import Foundation

/// Where the reviewer was in each review: what its page showed, kept across restarts (#376).
/// The Mac's own small file; the guide and its viewed steps are unchanged.
public struct ReviewPositions: Equatable {
    public struct Entry: Codable, Equatable {
        public var view: String
        public var at: Date
    }
    /// Guide ID → its place; the oldest are dropped beyond `limit`.
    public var entries: [String: Entry] = [:]
    public static let limit = 500
    public init() {}

    /// "summary", "comments", "all", "unassigned" or "step:<id>".
    static func encode(_ view: ReviewView) -> String {
        switch view {
        case .summary: return "summary"
        case .comments: return "comments"
        case .all: return "all"
        case .unassigned: return "unassigned"
        case .step(let id): return "step:" + id
        }
    }
    static func decode(_ text: String) -> ReviewView? {
        switch text {
        case "summary": return .summary
        case "comments": return .comments
        case "all": return .all
        case "unassigned": return .unassigned
        default:
            guard text.hasPrefix("step:"), text.count > 5 else { return nil }
            return .step(String(text.dropFirst(5)))
        }
    }

    public mutating func record(_ guideID: String, view: ReviewView, at date: Date = Date()) {
        entries[guideID] = Entry(view: Self.encode(view), at: date)
        guard entries.count > Self.limit else { return }
        for id in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(entries.count - Self.limit).map(\.key) { entries[id] = nil }
    }
    /// What the review's page opens on: its last place, unless its step isn't in the guide's latest version.
    public func view(for guide: ReviewGuide) -> ReviewView {
        guard let saved = entries[guide.id].flatMap({ Self.decode($0.view) }) else { return .summary }
        if case .step(let id) = saved, guide.latest?.step(id) == nil { return .summary }
        return saved
    }
}

extension ReviewPositions: Codable {
    private enum CodingKeys: String, CodingKey { case entries }
    /// An older or damaged file, or an entry it can't read, starts over rather than failing.
    public init(from decoder: Decoder) throws {
        self.init()
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        let read = (try? container.decode([String: LossyEntry].self, forKey: .entries)) ?? [:]
        for (id, value) in read { if let entry = value.entry { entries[id] = entry } }
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
    }
    private struct LossyEntry: Decodable {
        let entry: Entry?
        init(from decoder: Decoder) { entry = try? Entry(from: decoder) }
    }
}

/// The file they're in, read once and written after changes.
public final class ReviewPositionStore {
    public private(set) var positions: ReviewPositions
    private let file: URL?
    public init(file: URL?) {
        self.file = file
        positions = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder.positions.decode(ReviewPositions.self, from: $0) } ?? ReviewPositions()
    }
    /// Saves at once: it's one small file, changed as the reviewer moves between steps.
    public func record(_ guideID: String, view: ReviewView, at date: Date = Date()) {
        guard positions.entries[guideID]?.view != ReviewPositions.encode(view) else { return }
        positions.record(guideID, view: view, at: date)
        save()
    }
    public func remove(_ guideIDs: Set<String>) {
        guard guideIDs.contains(where: { positions.entries[$0] != nil }) else { return }
        for id in guideIDs { positions.entries[id] = nil }
        save()
    }
    private func save() {
        guard let file, let data = try? JSONEncoder.positions.encode(positions) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
    public func view(for guide: ReviewGuide) -> ReviewView { positions.view(for: guide) }
}

private extension JSONDecoder {
    static var positions: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}
private extension JSONEncoder {
    static var positions: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}
