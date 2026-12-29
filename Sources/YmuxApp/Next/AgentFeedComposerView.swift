import AppKit
import SwiftUI
import YmuxCore

/// TextKit 1 multiline text view dedicated to the right-hand native agent panel composer.
/// Deliberately separate from `AttachmentTextView` so `.reply` focus/dictation routing for
/// the left-hand Goal Discussion composer never collides with the right-hand agent panel.
final class FeedComposerTextView: NSTextView {
    var canSend: () -> Bool = { false }
    var onSubmit: () -> Void = {}
    var onFocusChange: (Bool) -> Void = { _ in }
    var matchesSendShortcut: (NSEvent) -> Bool = { Shortcuts.matches($0, .send) }

    override func becomeFirstResponder() -> Bool {
        if let color = textColor, insertionPointColor != color {
            insertionPointColor = color
        }
        let ok = super.becomeFirstResponder()
        if ok { onFocusChange(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocusChange(false) }
        return ok
    }

    override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              isEditable,
              window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        if matchesSendShortcut(event) {
            // Never interrupt active IME composition (e.g. Chinese/Japanese candidate confirmation).
            guard !hasMarkedText() else { return false }
            if canSend() {
                onSubmit()
            }
            // Always consume the send shortcut while this composer owns focus so it can never
            // leak to the Goal Discussion composer on the left.
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    func measuredHeight(forWidth width: CGFloat, minLines: Int = 1, maxLines: Int = 6) -> CGFloat {
        let activeFont = font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let lineHeight = layoutManager?.defaultLineHeight(for: activeFont) ?? ceil(activeFont.ascender - activeFont.descender + activeFont.leading)
        let verticalInset = textContainerInset.height * 2
        let minHeight = ceil(lineHeight * CGFloat(max(1, minLines)) + verticalInset)
        let maxHeight = ceil(lineHeight * CGFloat(max(minLines, maxLines)) + verticalInset)

        guard width > 1, let container = textContainer, let layoutManager else {
            return minHeight
        }
        let previousSize = container.containerSize
        let previousTracks = container.widthTracksTextView
        container.widthTracksTextView = false
        container.containerSize = NSSize(width: floor(width), height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        container.containerSize = previousSize
        container.widthTracksTextView = previousTracks

        let contentHeight = ceil(max(used.height, lineHeight) + verticalInset)
        return min(max(contentHeight, minHeight), maxHeight)
    }
}

/// Scroll view wrapper that reports width changes so the composer recalculates its wrapped height.
final class FeedComposerScrollView: NSScrollView {
    var onWidthChange: ((CGFloat) -> Void)?
    private var lastReportedWidth: CGFloat = 0

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let w = floor(newSize.width)
        if w > 1, abs(w - lastReportedWidth) >= 1 {
            lastReportedWidth = w
            onWidthChange?(w)
        }
    }
}

/// Multiline auto-growing composer for `AgentSessionFeedView`:
/// - Plain Return inserts a newline (native AppKit IME composition preserved).
/// - `⌘↩` (or the user's configured `.send` shortcut, including keypad Enter) sends/steers
///   strictly within this composer without leaking to Goal Discussion.
struct AgentFeedComposerEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var measuredHeight: CGFloat
    let fontSize: CGFloat
    let textColor: NSColor
    let isDisabled: Bool
    let placeholder: String
    let canSend: () -> Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> FeedComposerScrollView {
        let scroll = FeedComposerScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false

        let textView = FeedComposerTextView(usingTextLayoutManager: false)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.font = NSFont.systemFont(ofSize: fontSize)
        textView.textColor = textColor
        textView.insertionPointColor = textColor
        textView.delegate = context.coordinator
        textView.setAccessibilityIdentifier("agent-feed-composer")
        textView.setAccessibilityLabel(placeholder)

        scroll.documentView = textView
        scroll.onWidthChange = { [weak coordinator = context.coordinator, weak textView] width in
            guard let coordinator, let textView else { return }
            coordinator.recomputeHeight(textView: textView, width: width)
        }

        applyProps(to: textView, coordinator: context.coordinator)
        return scroll
    }

    func updateNSView(_ scroll: FeedComposerScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? FeedComposerTextView else { return }
        applyProps(to: textView, coordinator: context.coordinator)
        let width = scroll.contentSize.width > 1 ? scroll.contentSize.width : scroll.bounds.width
        if width > 1 {
            context.coordinator.recomputeHeight(textView: textView, width: width)
        }
    }

    private func applyProps(to textView: FeedComposerTextView, coordinator: Coordinator) {
        let targetFont = NSFont.systemFont(ofSize: fontSize)
        if textView.font != targetFont {
            textView.font = targetFont
        }
        if textView.textColor != textColor {
            textView.textColor = textColor
        }
        if textView.insertionPointColor != textColor {
            textView.insertionPointColor = textColor
        }
        let editable = !isDisabled
        if textView.isEditable != editable {
            textView.isEditable = editable
        }
        if textView.accessibilityLabel() != placeholder {
            textView.setAccessibilityLabel(placeholder)
        }
        textView.canSend = { coordinator.parent.canSend() }
        textView.onSubmit = { coordinator.parent.onSubmit() }
        textView.onFocusChange = { focused in
            DispatchQueue.main.async {
                if coordinator.parent.isFocused != focused {
                    coordinator.parent.isFocused = focused
                }
            }
        }

        if textView.string != text && !textView.hasMarkedText() {
            let sel = textView.selectedRange()
            textView.string = text
            let len = (text as NSString).length
            textView.setSelectedRange(NSRange(location: min(sel.location, len), length: 0))
            // Prevent undo from leaking a previous session's draft or a just-submitted message.
            textView.undoManager?.removeAllActions()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentFeedComposerEditor

        init(_ parent: AgentFeedComposerEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? FeedComposerTextView else { return }
            let updated = textView.string
            if parent.text != updated {
                parent.text = updated
            }
            let width = textView.enclosingScrollView?.contentSize.width ?? textView.bounds.width
            recomputeHeight(textView: textView, width: width)
        }

        func recomputeHeight(textView: FeedComposerTextView, width: CGFloat) {
            let target = textView.measuredHeight(forWidth: width, minLines: 1, maxLines: 6)
            if abs(parent.measuredHeight - target) >= 0.5 {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if abs(self.parent.measuredHeight - target) >= 0.5 {
                        self.parent.measuredHeight = target
                    }
                }
            }
        }
    }
}
