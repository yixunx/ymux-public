#if os(Linux)
import Foundation

// LINUX ONLY: Foundation APIs that macOS has and swift-corelibs-foundation doesn't.

/// English list joining as macOS's `ListFormatter` does it for en_US ("A, B, and C").
/// ymux's interface text is English.
enum ListFormatter {
    static func localizedString(byJoining strings: [String]) -> String {
        switch strings.count {
        case 0: return ""
        case 1: return strings[0]
        case 2: return strings[0] + " and " + strings[1]
        default: return strings.dropLast().joined(separator: ", ") + ", and " + strings[strings.count - 1]
        }
    }
}
#endif
