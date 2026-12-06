import Foundation

extension HostAPI {
    /// The viewing Mac's terminal background. Feature `terminal.appearance` (v2, #337).
    /// Transient host-wide state: the last Mac to connect or change its theme wins.
    public struct TerminalAppearance: Codable, Equatable, Sendable {
        /// Six hexadecimal RGB digits, without a leading #.
        public var background: String
        public init(background: String) { self.background = background }
    }
}
