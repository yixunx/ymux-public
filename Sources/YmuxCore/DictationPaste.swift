import Foundation

/// A dictation app's paste (#428). Apps such as Handy put the transcription on the
/// clipboard and post a synthetic ⌘V to the frontmost app. The event keeps the PID of the
/// process that posted it, so ymux can tell such a ⌘V from one typed on the keyboard
/// (PID 0) and send the text to the reply box's target.
public enum DictationPaste {
    /// Handy (https://handy.computer).
    public static let defaultApps = ["com.pais.handy"]

    /// Where keyboard focus is when the ⌘V arrives.
    public enum Focus: Equatable, Sendable {
        /// The editable reply box of a goal, the goal manager or quick chat.
        case replyBox
        /// Another place that takes typing: a Review comment box, the New Goal form, an agent
        /// terminal, a search field, an inline app.
        case otherTextInput
        /// No text input: the discussion, the sidebar, the canvas, the artifacts list.
        case noTextInput
    }

    public enum Outcome: Equatable, Sendable {
        /// The paste goes where it would anyway, and nothing else happens.
        case pasteAsUsual
        /// The paste goes into the focused reply box as usual; then the box sends, as ⌘↩ does.
        case pasteThenSend
        /// Auto-send is off. The reply box takes focus as with ⌘R and receives the text.
        case insertInReplyBox
        /// Send the transcription to the reply box's target without focusing the editor (#431).
        case sendDirectly
    }

    /// What a dictation app's ⌘V does. `sends` is Settings › General › Dictation › Send dictated text.
    public static func outcome(focus: Focus, pageHasReplyBox: Bool, sends: Bool) -> Outcome {
        switch focus {
        case .replyBox: return sends ? .pasteThenSend : .pasteAsUsual
        case .otherTextInput: return .pasteAsUsual
        case .noTextInput:
            guard pageHasReplyBox else { return .pasteAsUsual }
            return sends ? .sendDirectly : .insertInReplyBox
        }
    }

    /// An empty discussion box uses the request that focusing it would select.
    /// A draft can have a request of its own, which direct dictation leaves to that draft.
    public static func replyAction(draftIsEmpty: Bool, current: String?, requests: [String]) -> String? {
        draftIsEmpty ? ReplyTargetCycle.opening(current: current, requests: requests) : nil
    }

    /// ⌘V and no other modifier. `character` is the key's character without modifiers;
    /// key code 9 is V on an ANSI keyboard.
    public static func isPaste(keyCode: UInt16, character: String?, command: Bool, shift: Bool, option: Bool, control: Bool) -> Bool {
        command && !shift && !option && !control && (keyCode == 9 || character?.lowercased() == "v")
    }

    /// Whether the app that posted the event is one of the dictation apps. The keyboard's own
    /// events have PID 0, and an app that's gone or isn't an app has no bundle ID.
    public static func isDictationApp(sourcePID: Int64, ownPID: Int32, bundleID: String?, apps: [String]) -> Bool {
        guard sourcePID > 0, sourcePID != Int64(ownPID), let bundleID = cleaned(bundleID ?? "") else { return false }
        return apps.contains { $0.compare(bundleID, options: .caseInsensitive) == .orderedSame }
    }

    /// A bundle ID as typed or read from an app, or nil when it can't be one: reverse-DNS
    /// letters, digits, hyphens and underscores, with at least one dot.
    public static func cleaned(_ text: String) -> String? {
        let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }),
              id.unicodeScalars.allSatisfy({ ($0.isASCII && (CharacterSet.alphanumerics.contains($0))) || "-_.".unicodeScalars.contains($0) }) else { return nil }
        return id
    }

    /// The list with `bundleID` added at the end, unless it's already there (in any case) or
    /// isn't a bundle ID.
    public static func adding(_ bundleID: String, to apps: [String]) -> [String] {
        guard let id = cleaned(bundleID), !apps.contains(where: { $0.compare(id, options: .caseInsensitive) == .orderedSame }) else { return apps }
        return apps + [id]
    }
}
