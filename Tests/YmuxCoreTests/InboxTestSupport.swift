@testable import YmuxCore

extension InboxSession {
    /// Brings a request in front of the user: on the goal in front of them it's chosen, else Next
    /// goes on to the next goal (#399). Bounded, so a test that can't get there fails instead of spinning.
    @discardableResult func reach(_ match: (InboxItem) -> Bool) -> Bool {
        for _ in 0..<50 {
            if let current, match(current) { return true }
            if let row = rows.first(where: { match($0.item) }) { return choose(row.item) }
            guard next() else { return false }
        }
        return false
    }
}
