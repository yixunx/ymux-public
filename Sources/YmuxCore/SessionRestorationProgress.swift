import Foundation

/// Transient startup progress, independent of the transport/terminal identity.
public struct SessionRestorationProgress: Equatable {
    public internal(set) var total: Int
    public internal(set) var restored = 0
    public internal(set) var failed = 0
    public var status: String { "\(restored)/\(total) sessions restored" }
    public var failureDescription: String {
        "\(failed) \(failed == 1 ? "session could" : "sessions could") not be restored."
    }
    public init(total: Int) { self.total = total }
}
