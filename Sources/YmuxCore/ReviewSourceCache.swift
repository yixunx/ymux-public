import Foundation

/// The last sources the Review tab read (#291), by guide and version, so a tab that opens
/// again shows the previous read at once while it reads the checkout again. Bounded in
/// count and in size (`ReviewSource.estimatedBytes`); the newest source is always kept.
/// The local host keeps one on its coordinator, a remote host one of its own, which it also
/// shows while the host is offline.
public struct ReviewSourceCache: Sendable {
    public static let defaultCount = 3
    public static let defaultBytes = 64 * 1024 * 1024
    struct Entry: Sendable { var key: String; var ticket: Int; var bytes: Int; var source: ReviewSource }
    let count: Int, bytes: Int
    private var entries: [Entry] = []
    private var issued = 0

    public init(count: Int = defaultCount, bytes: Int = defaultBytes) { self.count = max(1, count); self.bytes = bytes }

    static func key(_ guideID: String, _ version: Int) -> String { guideID + "|\(version)" }

    /// A ticket for a read about to start. Reads can overlap (a refresh while another runs):
    /// `store` keeps a source only when no read that started later stored one first.
    public mutating func begin() -> Int { issued += 1; return issued }

    /// The source last kept for a guide version.
    public func source(guideID: String, version: Int) -> ReviewSource? {
        entries.last { $0.key == Self.key(guideID, version) }?.source
    }

    /// Keeps a finished source, unless a later read's is kept already. A source that couldn't
    /// read the diff, or whose scan hasn't run, isn't kept. Returns whether it was.
    @discardableResult public mutating func store(_ source: ReviewSource, ticket: Int) -> Bool {
        guard source.error == nil, !source.workingTreePending else { return false }
        let key = Self.key(source.guideID, source.version)
        if let kept = entries.first(where: { $0.key == key }), kept.ticket > ticket { return false }
        entries.removeAll { $0.key == key }
        entries.append(Entry(key: key, ticket: ticket, bytes: source.estimatedBytes, source: source))
        while entries.count > 1, entries.count > count || totalBytes > bytes { entries.removeFirst() }
        return true
    }

    mutating func remove(guideIDs: Set<String>) {
        entries.removeAll { guideIDs.contains($0.source.guideID) }
    }

    public var totalBytes: Int { entries.reduce(0) { $0 + $1.bytes } }
    public var storedCount: Int { entries.count }
}
