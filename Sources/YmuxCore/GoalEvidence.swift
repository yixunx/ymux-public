import Foundation
import YmuxProtocol

/// A goal session's reported result. Inbox delivery forgets a report once it is
/// acknowledged and a session keeps only its latest result, so a replaced or
/// compacted owner had no way to recover earlier findings (#118).
public struct GoalEvidence: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var sessionID: String
    public var title: String
    public var turnID: String
    public var outcome: String
    public var text: String
    public var createdAt = Date()
}

@MainActor extension Coordinator {
    nonisolated static let goalEvidenceLimit = 40
    nonisolated static let goalEvidencePreview = 800
    nonisolated static let goalEvidenceIndexPreview = 100
    nonisolated static let goalEvidenceRecent = 3

    /// Records a finished turn of a session working on a goal, not the owner's own turns.
    func recordGoalEvidence(sessionID: String, turnID: String) {
        guard let session = state.sessions.first(where: { $0.id == sessionID }), let goalID = session.goalID, !session.isStandalone,
              let i = state.goals?.firstIndex(where: { $0.id == goalID }), state.goals?[i].managerID != sessionID,
              !session.latestOutput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var evidence = state.goals?[i].workerEvidence ?? []
        guard !evidence.contains(where: { $0.sessionID == sessionID && $0.turnID == turnID }) else { return }
        evidence.append(GoalEvidence(sessionID: sessionID, title: session.title, turnID: turnID, outcome: session.lastOutcome, text: session.latestOutput))
        state.goals?[i].workerEvidence = Array(evidence.suffix(Self.goalEvidenceLimit))
    }

    /// Index every retained result, newest first. A cursor expands older
    /// previews and an entry ID retrieves the full report and timestamp.
    func goalEvidencePage(_ goal: Goal, beforeID: String, limit: Int, sessionID: String = "", entryID: String = "") -> Object {
        if !entryID.isEmpty {
            guard let entry = goal.workerEvidence?.first(where: { $0.id == entryID }) else { return ["entries": [Object](), "next_before_id": NSNull(), "total": 0, "note": "No retained worker result has this evidence_id"] }
            var item: Object = ["id": entry.id, "session_id": entry.sessionID, "session": entry.title, "text": entry.text, "created_at": HostISO8601().string(from: entry.createdAt)]
            if entry.outcome != "completed" { item["outcome"] = entry.outcome }
            return ["entries": [item], "next_before_id": NSNull(), "total": 1]
        }
        let all = Array((goal.workerEvidence ?? []).reversed()).filter { sessionID.isEmpty || $0.sessionID == sessionID }
        let start = beforeID.isEmpty ? 0 : (all.firstIndex { $0.id == beforeID }.map { $0 + 1 } ?? all.count)
        let expandedCount = beforeID.isEmpty ? Self.goalEvidenceRecent : max(1, min(10, limit))
        let page = beforeID.isEmpty ? all : Array(all.dropFirst(start).prefix(expandedCount))
        let entries = page.enumerated().map { index, entry -> Object in
            let expanded = index < expandedCount
            let size = expanded ? Self.goalEvidencePreview : Self.goalEvidenceIndexPreview
            var item: Object = ["id": entry.id, "session_id": entry.sessionID, "session": entry.title]
            let abnormal = entry.outcome != "completed"
            if abnormal { item["outcome"] = entry.outcome }
            if entry.text.count <= size {
                item["text"] = entry.text
            } else {
                item["truncated"] = true
                let tail = expanded || abnormal ? size / 2 : 0
                item["text"] = String(entry.text.prefix(size - tail)) + "…" + String(entry.text.suffix(tail))
            }
            return item
        }
        let lastExpanded = min(all.count, start + expandedCount)
        return ["entries": entries, "next_before_id": lastExpanded < all.count && lastExpanded > 0 ? all[lastExpanded - 1].id as Any : NSNull(), "total": all.count]
    }
}
