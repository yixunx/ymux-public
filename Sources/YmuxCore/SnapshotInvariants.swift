import Foundation

extension Snapshot {
    /// Structural invariants of the workspace (#121): IDs are unique and links
    /// between items point at items that exist. Returns each violation found;
    /// empty when the workspace is consistent. `checkLedger` can skip a goal's
    /// discussion, for one already checked and unchanged.
    public func violations(checkLedger: (Goal) -> Bool = { _ in true }) -> [String] {
        var found: [String] = []
        func unique(_ ids: [String], _ what: String) {
            var seen = Set<String>()
            for id in ids where !seen.insert(id).inserted { found.append("duplicate \(what) \(id)") }
        }
        let goals = self.goals ?? []
        unique(sessions.map(\.id), "session")
        unique(goals.map(\.id), "goal")
        unique(goalOrder ?? [], "goal order entry")
        let goalIDs = Set(goals.map(\.id)), sessionIDs = Set(sessions.map(\.id))
        for goal in goals {
            if checkLedger(goal) { unique((goal.ledgerEntries ?? []).map(\.id), "discussion entry in goal \(goal.id)") }
            if let parent = goal.parentGoalID, !goalIDs.contains(parent) { found.append("goal \(goal.id) has missing parent \(parent)") }
            unique((goal.reviewGuides ?? []).map(\.id), "review guide in goal \(goal.id)")
            for guide in goal.reviewGuides ?? [] where guide.goalID != goal.id { found.append("review guide \(guide.id) is stored on goal \(goal.id) but names goal \(guide.goalID)") }
        }
        // Parent links must not loop.
        let parents = Dictionary(goals.compactMap { goal in goal.parentGoalID.map { (goal.id, $0) } }, uniquingKeysWith: { a, _ in a })
        for start in parents.keys {
            var seen: Set<String> = [start], next = parents[start]
            while let id = next {
                if !seen.insert(id).inserted { found.append("goal \(start) is its own ancestor"); break }
                next = parents[id]
            }
        }
        for session in sessions {
            for (field, goal) in [("goal", session.goalID), ("lead goal", session.coordinatorGoalID), ("side-chat goal", session.sideChatGoalID)] {
                if let goal, !goalIDs.contains(goal) { found.append("session \(session.id) has missing \(field) \(goal)") }
            }
        }
        for (goal, session) in goalPinnedSessionIDs ?? [:] where !goalIDs.contains(goal) || !sessionIDs.contains(session) {
            found.append("pinned session \(session) for goal \(goal) is missing")
        }
        return found
    }
}
