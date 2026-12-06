import AppKit

public enum TerminalKeyRouting {
    /// AppKit treats Control-Return as the keyboard equivalent for opening the
    /// focused view's context menu. Terminal programs use it as a key (Claude
    /// Code's "send now"), so the terminal must claim it before AppKit does,
    /// as upstream Ghostty does. Command chords stay menu shortcuts.
    public static func claimsKeyEquivalent(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.charactersIgnoringModifiers == "\r"
            && event.modifierFlags.contains(.control) && !event.modifierFlags.contains(.command)
    }
}
