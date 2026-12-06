import Foundation

/// A view's state for the goal it shows (#268). The goal page used to be rebuilt for each
/// goal (`.id(goalID)`), which started its state over but cost most of a switch. The page
/// is now kept across goals and holds its per-goal state here: reading it for any goal but
/// the one it was last written for gives the initial value, so each goal still opens
/// fresh (and so does a goal you come back to), with no frame showing the last goal's
/// state. Only the current goal's value is kept.
public struct GoalScoped<Value> {
    public let initial: Value
    public private(set) var goalID: String?
    private var stored: Value
    public init(_ initial: Value) { self.initial = initial; stored = initial }
    public func value(for goalID: String) -> Value { goalID == self.goalID ? stored : initial }
    public mutating func set(_ value: Value, for goalID: String) { self.goalID = goalID; stored = value }
    /// Changes the goal's value in place, starting from the initial value for a new goal.
    public mutating func update(for goalID: String, _ change: (inout Value) -> Void) {
        var value = value(for: goalID); change(&value); set(value, for: goalID)
    }
}
