import Foundation
import YmuxProtocol

/// The text of the macOS notification for an agent's post to a goal's discussion.
/// It only names the goal and whether the post asks something new of the user (#150);
/// the post itself is read in the discussion the notification opens.
public struct GoalNotification: Equatable {
    public var goalID: String
    public var entryID: String
    public var title: String
    public var body: String

    public static let update = "Received an update"
    public static let needsYou = "Needs you: a new action is waiting"
    public static let localTask = "Needs you: approve a step to run on this Mac"
    /// A remote lead's line asking the Mac for a local task (#313): it needs the user, also in the background.
    public static let localTaskKind = "local_task"

    /// Requests include new human actions, local task approvals and background problem alerts.
    /// Unread tracking uses the ledger independently of this Mac's delivery filter.
    public init?(goal: Goal, entry: GoalLedgerEntry, background: Bool = false, onlyRequests: Bool = false) {
        guard Self.notifies(entry, background: background) else { return nil }
        if Self.isBackgroundAlert(entry) {
            body = String(GoalReference.plainLinks(entry.body).prefix(300))  // A goal link (#478) by its label.
        } else if entry.kind == Self.localTaskKind {
            body = Self.localTask
        } else if !entry.actions.isEmpty {
            // A post's actions are only the ones it added (#150).
            body = Self.needsYou
        } else {
            guard !onlyRequests else { return nil }
            body = Self.update
        }
        goalID = goal.id; entryID = entry.id
        title = goal.title.isEmpty ? "Goal" : goal.title
    }

    /// An agent's post: what notifies the user and marks the goal as having unseen updates (#200).
    public static func isAgentPost(_ entry: GoalLedgerEntry) -> Bool {
        entry.deletedAt == nil && !["human", "ymux", "goal"].contains(entry.authorID)
    }
    /// Whether a post notifies the user and marks the goal unseen. A background goal's
    /// posts do only when they add an action for the user (#279).
    public static func notifies(_ entry: GoalLedgerEntry, background: Bool) -> Bool {
        (isAgentPost(entry) && (!background || !entry.actions.isEmpty || entry.kind == localTaskKind)) || isBackgroundAlert(entry)
    }
    /// ymux's entry saying a background goal left Background because of a problem (#295). It's
    /// added once per problem (`reconcileBackgroundGoals`), so it notifies once.
    public static func isBackgroundAlert(_ entry: GoalLedgerEntry) -> Bool {
        entry.deletedAt == nil && entry.authorID == "ymux" && entry.kind == BackgroundProblem.entryKind
    }
}
