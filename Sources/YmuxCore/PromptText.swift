import Foundation

/// Untrusted text inside the tags ymux puts in agents' prompts: repository
/// code, agent replies, goal titles, discussion entries (#188 review R23-1).
/// Only a `<` that would open or close one of ymux's own structural tags, in
/// any case and spacing, with `/` or a JSON-escaped `\/`, becomes `&lt;`;
/// everything else, such as `List<String>` or HTML in code, stays as it is.
enum PromptText {
    /// Every container tag ymux writes into a prompt. New ones use an underscore
    /// or hyphen, which a test relies on to find them in the sources (RV23-1).
    /// `diff_excerpt` is no longer written but stays for messages saved before.
    static let tags = ["review_comment", "review_reply", "review_update_request", "user_text", "commented_lines", "diff_excerpt", "thread", "drift", "user_reply", "unseen_entries",
                       "routing_instructions", "ymux-application-context", "ymux_node", "ymux_move", "review_proofread", "comment_to_post",
                       "send_user_message_question_reply"]
    private static let pattern = try! NSRegularExpression(pattern: #"<(?=\s*\\?/?\s*(?:"# + tags.joined(separator: "|") + #")\b)"#, options: [.caseInsensitive])

    static func neutralized(_ text: String) -> String {
        guard text.contains("<") else { return text }
        return pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "&lt;")
    }
}
