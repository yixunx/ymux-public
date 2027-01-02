import Foundation

/// A short-lived receipt for a list removal. The artifact is kept server-side so undo
/// can only restore the exact entry that was removed, with all its metadata.
struct GoalArtifactRemoval {
    let goalID: String
    let artifact: GoalArtifact
    let index: Int
    let previousID: String?
    let nextID: String?
    let expiresAt: Date
}

extension Coordinator {
    public func setGoalArtifactPinned(_ goalID: String, artifactID: String, pinned: Bool, expectedRevision: Int) throws {
        let (goalIndex, artifacts, index) = try artifactTarget(goalID, artifactID: artifactID, revision: expectedRevision)
        guard artifacts[index].isPinned != pinned else { return }
        var changed = artifacts
        let now = Date()
        changed[index].pinnedAt = pinned ? now : nil
        try saveGoalArtifacts(changed, at: goalIndex, event: pinned ? "goal.artifact_pinned" : "goal.artifact_unpinned", now: now)
    }

    /// Removes the entry from the goal's list, and returns a token for undo. Files and
    /// worktrees on disk are untouched.
    public func removeGoalArtifact(_ goalID: String, artifactID: String, expectedRevision: Int) throws -> UUID {
        try removeGoalArtifact(goalID, artifactID: artifactID, expectedRevision: expectedRevision, now: Date())
    }

    func removeGoalArtifact(_ goalID: String, artifactID: String, expectedRevision: Int, now: Date) throws -> UUID {
        let (goalIndex, artifacts, index) = try artifactTarget(goalID, artifactID: artifactID, revision: expectedRevision)
        var changed = artifacts
        let artifact = changed.remove(at: index)
        try saveGoalArtifacts(changed, at: goalIndex, event: "goal.artifact_removed", now: now)

        let token = UUID()
        artifactRemovals[token] = GoalArtifactRemoval(
            goalID: goalID, artifact: artifact, index: index,
            previousID: index > 0 ? artifacts[index - 1].id : nil,
            nextID: changed.indices.contains(index) ? changed[index].id : nil,
            expiresAt: now.addingTimeInterval(30))
        expireArtifactRemovals(now)
        if artifact.appSnapshot != nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(30))
                self?.expireArtifactRemovals(Date())
            }
        }
        return token
    }

    private func expireArtifactRemovals(_ now: Date) {
        for (token, removal) in artifactRemovals where removal.expiresAt <= now {
            artifactRemovals[token] = nil
            if let snapshot = removal.artifact.appSnapshot { discardUnusedApps([snapshot], goalID: removal.goalID) }
        }
    }

    public func undoGoalArtifactRemoval(_ goalID: String, token: UUID) throws {
        try undoGoalArtifactRemoval(goalID, token: token, now: Date())
    }

    func undoGoalArtifactRemoval(_ goalID: String, token: UUID, now: Date) throws {
        try ensureGoalNotMoving(goalID)
        expireArtifactRemovals(now)
        guard let removal = artifactRemovals[token], removal.goalID == goalID,
              let goalIndex = state.goals?.firstIndex(where: { $0.id == goalID }) else {
            throw YmuxError.message("The time to undo this removal has passed.")
        }
        var artifacts = state.goals?[goalIndex].artifacts ?? []
        guard !artifacts.contains(where: { $0.hasSameTarget(as: removal.artifact) }) else {
            throw YmuxError.message("An artifact with this link is already on the goal.")
        }
        // Use the original neighbors when other entries changed during the undo window.
        let next = artifacts.firstIndex { $0.id == removal.nextID }
        let previous = artifacts.firstIndex { $0.id == removal.previousID }.map { $0 + 1 }
        artifacts.insert(removal.artifact, at: next ?? previous ?? min(removal.index, artifacts.count))
        try saveGoalArtifacts(artifacts, at: goalIndex, event: "goal.artifact_removal_undone", now: now)
        artifactRemovals[token] = nil
    }

    private func artifactTarget(_ goalID: String, artifactID: String, revision: Int) throws -> (Int, [GoalArtifact], Int) {
        try ensureGoalNotMoving(goalID)
        guard let goalIndex = state.goals?.firstIndex(where: { $0.id == goalID }), let goal = state.goals?[goalIndex],
              goal.revision == revision, let artifacts = goal.artifacts,
              let index = artifacts.firstIndex(where: { $0.id == artifactID }) else {
            throw YmuxError.message("Goal changed; check its current artifacts")
        }
        return (goalIndex, artifacts, index)
    }

    private func saveGoalArtifacts(_ artifacts: [GoalArtifact], at index: Int, event: String, now: Date) throws {
        let before = state.goals
        state.goals?[index].artifacts = artifacts
        state.goals?[index].revision += 1
        state.goals?[index].updatedAt = now
        do { try persist(event) } catch { state.goals = before; throw error }
    }
}
