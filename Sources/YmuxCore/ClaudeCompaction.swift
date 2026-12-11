import Foundation

struct ClaudeCompactionBoundary: Codable, Equatable, Sendable {
    var id: String
    var milliseconds: Double

    static func isMainBoundary(_ row: Object) -> Bool {
        string(row["type"]) == "system" && string(row["subtype"]) == "compact_boundary"
            && row["isSidechain"] as? Bool != true
    }
}

struct ClaudeCompactionState: Codable, Equatable {
    var threadID: String
    var heldSince: Double?
    var boundary: ClaudeCompactionBoundary?
    var checkedTranscript: Bool?
    var compactedAt: Double?
}

/// Keeps the byte position of the last complete JSONL row. File I/O is off the main actor.
actor ClaudeCompactionScanner {
    static let tailLimit = 4 * 1024 * 1024

    private struct Cursor {
        var threadID: String
        var path: URL
        var file: NSNumber?
        var device: NSNumber?
        var through: UInt64
        var boundary: ClaudeCompactionBoundary?
    }
    struct Read: Sendable {
        var boundary: ClaudeCompactionBoundary?
        var bytes: Int
    }
    private var cursors: [String: Cursor] = [:]

    func read(sessionID: String, threadID: String, workspace: String, projects: URL) -> Read? {
        let previous = cursors[sessionID].flatMap { $0.threadID == threadID ? $0 : nil }
        let path = previous?.path ?? Coordinator.claudeTranscriptURL(threadID: threadID, workspace: workspace, projects: projects)
        guard let path, let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let handle = try? FileHandle(forReadingFrom: path) else { return nil }
        defer { try? handle.close() }
        let file = attributes[.systemFileNumber] as? NSNumber, device = attributes[.systemNumber] as? NSNumber
        guard let size = try? handle.seekToEnd() else { return nil }
        let cursor = previous.flatMap { $0.file == file && $0.device == device && size >= $0.through ? $0 : nil }
        let from = cursor?.through ?? 0
        let limit = UInt64(Self.tailLimit)
        let start = max(from, size > limit ? size - limit : 0)
        var boundary = cursor?.boundary
        var through = from
        var count = 0
        if size > start {
            guard (try? handle.seek(toOffset: start)) != nil,
                  let data = try? handle.read(upToCount: Int(size - start)) else { return nil }
            count = data.count
            if let end = data.lastIndex(of: UInt8(ascii: "\n")) {
                let first = start == from ? 0 : (data.firstIndex(of: UInt8(ascii: "\n")) ?? end) + 1
                if first <= end {
                    let marker = Data("compact_boundary".utf8)
                    for row in data[first..<end].split(separator: UInt8(ascii: "\n")) where row.range(of: marker) != nil {
                        guard let value = (try? JSONSerialization.jsonObject(with: Data(row))) as? Object,
                              ClaudeCompactionBoundary.isMainBoundary(value), let stamp = value["timestamp"] as? String,
                              let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp))
                                ?? (try? Date.ISO8601FormatStyle().parse(stamp)) else { continue }
                        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
                        if milliseconds >= (boundary?.milliseconds ?? 0) {
                            boundary = ClaudeCompactionBoundary(id: value["uuid"] as? String ?? stamp, milliseconds: milliseconds)
                        }
                    }
                }
                through = start + UInt64(end + 1)
            }
        }
        cursors[sessionID] = Cursor(threadID: threadID, path: path, file: file, device: device, through: through, boundary: boundary)
        return Read(boundary: boundary, bytes: count)
    }
}

@MainActor extension Coordinator {
    private func claudeCompactions(for session: Session) -> ClaudeCompactionState {
        if let record = session.claudeCompaction, record.threadID == session.threadID { return record }
        // Older lead receipts carry an acceptance time in their ID. A historical
        // boundary by itself does not show that the old held text is gone.
        let receipt = session.contextHistory.flatMap { $0.held.threadID == session.threadID ? $0.lastReceipt : nil }
        let legacy = receipt?.split(separator: ":").last?.split(separator: ".").first.flatMap { Double($0) }
        return ClaudeCompactionState(threadID: session.threadID, heldSince: legacy)
    }

    @discardableResult
    func refreshClaudeCompaction(_ session: Session) async -> Double? {
        guard session.provider == .claude, !session.threadID.isEmpty else { return nil }
        let reading = await claudeCompactionScanner.read(sessionID: session.id, threadID: session.threadID, workspace: session.workspace, projects: claudeProjectsDirectory)
        guard let index = state.sessions.firstIndex(where: { $0.id == session.id && $0.threadID == session.threadID && $0.provider == .claude && !$0.archived }) else { return nil }
        var record = claudeCompactions(for: state.sessions[index])
        if let reading {
            let wasChecked = record.checkedTranscript == true
            record.checkedTranscript = true
            if let boundary = reading.boundary, boundary.id != record.boundary?.id,
               boundary.milliseconds >= (record.boundary?.milliseconds ?? 0) {
                record.boundary = boundary
                if wasChecked || record.heldSince.map({ $0 < boundary.milliseconds }) == true {
                    applyClaudeCompaction(index, record: &record, milliseconds: boundary.milliseconds)
                }
            }
            saveClaudeCompaction(index, record)
        }
        return record.compactedAt
    }

    /// A boundary dated during the hook has already been handled, even if its write arrives late.
    func noteClaudeCompactionHook(_ index: Int, threadID: String, started: Double, finished: Double) {
        let session = state.sessions[index]
        guard session.provider == .claude, session.threadID == threadID else { return }
        var record = claudeCompactions(for: session)
        guard (record.compactedAt ?? 0) < started else { return }
        applyClaudeCompaction(index, record: &record, milliseconds: finished)
        saveClaudeCompaction(index, record)
    }

    /// Acceptance can arrive late. A receipt for an older prompt must not restore lost context.
    func noteClaudeContextOffer(_ index: Int, threadID: String, milliseconds: Double) -> Bool {
        let session = state.sessions[index]
        guard session.provider == .claude, session.threadID == threadID else { return true }
        var record = claudeCompactions(for: session)
        record.heldSince = milliseconds
        saveClaudeCompaction(index, record)
        return (record.compactedAt ?? 0) <= milliseconds
    }

    func claudeContextHeldSince(_ session: Session) -> Double? { claudeCompactions(for: session).heldSince }

    private func applyClaudeCompaction(_ index: Int, record: inout ClaudeCompactionState, milliseconds: Double) {
        guard milliseconds > (record.compactedAt ?? 0) else { return }
        record.compactedAt = milliseconds
        if record.heldSince.map({ $0 < milliseconds }) ?? true {
            invalidateApplicationContext(index, threadID: record.threadID, cause: .compacted)
            if state.sessions[index].claudeHeldContext?.threadID == record.threadID { state.sessions[index].claudeHeldContext = nil }
        }
        forgetDeliveredContext(threadID: record.threadID)
        forgetContext(index)
    }

    private func saveClaudeCompaction(_ index: Int, _ record: ClaudeCompactionState) {
        guard state.sessions[index].claudeCompaction != record else { return }
        state.sessions[index].claudeCompaction = record
        saveUI()
    }
}
