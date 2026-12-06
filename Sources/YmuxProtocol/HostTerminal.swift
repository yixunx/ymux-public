import Foundation

/// Remote terminals (protocol 2, feature `terminals`; docs/host-api.md, "Terminals").
///
/// An agent's terminal runs on the host, on a pseudo-terminal: Claude Code's process is
/// the agent itself, and for a Codex session the host starts Codex's TUI as a client of
/// its own Codex host. A client attaches to it over the same connection as everything
/// else: it gets the terminal's modes (`TerminalAttached.prelude`), the program redraws
/// at the client's size, and from then on `terminal.output` events carry what the program
/// writes. Keys go back with `terminal.input`, and a new size with `terminal.resize`.
///
/// Output isn't part of the workspace's revision order: each terminal's events carry
/// their own `seq`, starting at 1 after each attach, so a client can tell a gap (it then
/// attaches again). The host batches output (a few milliseconds, at most 64 KB an event).
extension HostAPI {
    public struct TerminalAttach: Codable, Sendable, Equatable {
        public var sessionID: String
        public var columns: Int; public var rows: Int
        public init(sessionID: String, columns: Int, rows: Int) { self.sessionID = sessionID; self.columns = columns; self.rows = rows }
    }
    public struct TerminalAttached: Codable, Sendable, Equatable {
        /// Names this attachment in the other terminal calls and events.
        public var terminalID: String
        public var sessionID: String
        /// Escape sequences that put a fresh terminal into the program's modes (alternate
        /// screen, mouse, bracketed paste, keyboard flags). Write it before any output.
        public var prelude: String
        /// The program's recent output as plain text, for a client that shows something
        /// before the redraw arrives; may be empty.
        public var recentText: String
        public init(terminalID: String, sessionID: String, prelude: String, recentText: String) {
            self.terminalID = terminalID; self.sessionID = sessionID; self.prelude = prelude; self.recentText = recentText
        }
    }
    public struct TerminalInput: Codable, Sendable, Equatable {
        public var terminalID: String; public var data: Data
        public init(terminalID: String, data: Data) { self.terminalID = terminalID; self.data = data }
        /// Keys and pastes are split into requests of at most this many bytes.
        public static let maximumLength = 256 * 1024
    }
    public struct TerminalResize: Codable, Sendable, Equatable {
        public var terminalID: String; public var columns: Int; public var rows: Int
        public init(terminalID: String, columns: Int, rows: Int) { self.terminalID = terminalID; self.columns = columns; self.rows = rows }
    }
    public struct TerminalRef: Codable, Sendable, Equatable {
        public var terminalID: String
        public init(terminalID: String) { self.terminalID = terminalID }
    }
    /// Event `terminal.output`.
    public struct TerminalOutput: Codable, Sendable, Equatable {
        public var terminalID: String; public var seq: Int; public var data: Data
        public init(terminalID: String, seq: Int, data: Data) { self.terminalID = terminalID; self.seq = seq; self.data = data }
        public static let maximumLength = 64 * 1024
    }
    /// Event `terminal.ended`: the program exited (`status`, 128 + signal, nil if unknown)
    /// or the host stopped the attachment (`reason`). The terminal ID is no longer valid.
    public struct TerminalEnded: Codable, Sendable, Equatable {
        public var terminalID: String; public var status: Int?; public var reason: String
        public init(terminalID: String, status: Int?, reason: String) { self.terminalID = terminalID; self.status = status; self.reason = reason }
    }
}
