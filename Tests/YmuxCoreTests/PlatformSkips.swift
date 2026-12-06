import XCTest

/// Skips a test on Linux that needs something YmuxCore doesn't have there yet;
/// does nothing on macOS. docs/development.md ("Linux tests") lists them.
func skipOnLinux(_ reason: LinuxGap) throws {
    #if os(Linux)
    throw XCTSkip("Linux: " + reason.rawValue)
    #endif
}

enum LinuxGap: String {
    case urlSessionWebSocket = "checks URLSessionWebSocketTask itself, which needs libcurl with WebSocket support (Ubuntu 22.04 has 7.81); ymux uses LoopbackWebSocket there"
    case markdown = "Foundation can't parse Markdown (AttributedString(markdown:)), so inline Markdown stays text"
    case appBinary = "checks the built macOS app"
}
