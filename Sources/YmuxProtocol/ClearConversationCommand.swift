import Foundation

/// The keyboard shortcut expressed as a reply, used by the goal manager and quick chat composers.
public enum ClearConversationCommand {
    public static func matches(_ text: String, hasAttachments: Bool = false) -> Bool {
        !hasAttachments && text.trimmingCharacters(in: .whitespacesAndNewlines) == "/clear"
    }
}
