import AppKit
import SwiftUI

/// Snapshot for one paste. Reuse the same Markdown both for checking the
/// proposed edit and for inserting it. A drop never converts dragged text.
public final class EditorPaste {
    public let board: NSPasteboard
    public let draft: String
    public let selection: NSRange
    public let asText: Bool
    public let isDrop: Bool
    public lazy var markdown = asText ? nil : PastedLinks.markdown(from: board)

    public init(_ board: NSPasteboard, draft: String, selection: NSRange, asText: Bool = false, isDrop: Bool = false) {
        self.board = board; self.draft = draft; self.selection = selection; self.asText = asText; self.isDrop = isDrop
    }
}

/// Plain Markdown editing with native selection, undo and input-method handling.
public struct AttachmentTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let label: String
    let backgroundColor: NSColor
    let autohidesScrollers: Bool
    let handle: Handle?
    let attachmentPaste: (EditorPaste) throws -> String?
    let onEscape: (() -> Bool)?
    public var fontSize: CGFloat
    /// Setting `focused` to true makes the editor first responder; it becomes
    /// false when the editor loses focus. `onEscape` runs for Esc outside an
    /// input-method composition; returning true consumes the key.
    public init(text: Binding<String>, focused: Binding<Bool>, fontSize: CGFloat = NSFont.systemFontSize, backgroundColor: NSColor = .textBackgroundColor, label: String = "Goal reply Markdown", autohidesScrollers: Bool = false, onEscape: (() -> Bool)? = nil, handle: Handle? = nil, attachmentPaste: @escaping (EditorPaste) throws -> String?) {
        _text = text; _focused = focused; self.fontSize = fontSize; self.backgroundColor = backgroundColor; self.label = label
        self.autohidesScrollers = autohidesScrollers; self.onEscape = onEscape; self.handle = handle; self.attachmentPaste = attachmentPaste
    }
    /// Lets a file picker use the editor's selection and native undo when it closes.
    @MainActor public final class Handle {
        fileprivate weak var view: AttachmentTextView?
        public init() {}
        public func insertAttachment(_ markdown: String) -> Bool {
            guard let view, view.window != nil else { return false }
            view.insertAttachment(markdown)
            return true
        }
        /// Whether `view` is this editor's text view.
        public func owns(_ view: NSView?) -> Bool { view != nil && self.view === view }
        /// Puts `text` in at the cursor, replacing the selection, with undo, as pasting plain
        /// text does (#428: a dictation app's text).
        public func insertAtCursor(_ text: String) -> Bool {
            guard let view, view.window != nil, view.isEditable else { return false }
            view.insertText(text, replacementRange: view.selectedRange())
            return true
        }
    }
    public func makeCoordinator() -> Bridge { Bridge(self) }
    public func makeNSView(context: Context) -> NSScrollView {
        let scroll = AttachmentScrollView()
        scroll.hasVerticalScroller = true; scroll.borderType = .noBorder
        // TextKit 1. TextKit 2 swaps the view that draws the edited paragraph on every key, and in
        // a SwiftUI page each swap changes the window's constraints, so SwiftUI measures and lays
        // out the whole page again (about 2 ms a key). It is also far slower on long text:
        // 20 ms a key at 30,000 characters, 200 ms in long Chinese or emoji text.
        let view = AttachmentTextView(usingTextLayoutManager: false)
        view.isRichText = false; view.importsGraphics = false; view.allowsUndo = true
        view.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 5, height: 5)
        view.setAccessibilityLabel(label)
        view.delegate = context.coordinator
        scroll.documentView = view
        return scroll
    }
    public func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? AttachmentTextView else { return }
        handle?.view = view
        if view.font?.pointSize != fontSize {
            view.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        }
        view.backgroundColor = backgroundColor; scroll.backgroundColor = backgroundColor
        if scroll.autohidesScrollers != autohidesScrollers { scroll.autohidesScrollers = autohidesScrollers }
        // A clear editor lets its container's (theme) color show; drawing it still left
        // the system text background (white, or #1e1e1e in dark mode) behind it (#213).
        let draws = backgroundColor.alphaComponent > 0
        if view.drawsBackground != draws { view.drawsBackground = draws; scroll.drawsBackground = draws; scroll.contentView.drawsBackground = draws }
        view.attachmentPaste = attachmentPaste
        view.focusChanged = { context.coordinator.parent.focused = $0 }
        view.escape = onEscape
        // Take focus when the binding turns true (Reply, ⌘R); the editor used to
        // only report focus, so keystrokes went to whatever had it before.
        // A click can already have focused the editor before SwiftUI updates the binding.
        // In that case, don't enqueue another request that could steal a find field's focus.
        if focused && !context.coordinator.requestedFocus && view.window?.firstResponder !== view {
            let bridge = context.coordinator
            DispatchQueue.main.async { [weak view, weak bridge] in
                guard bridge?.parent.focused == true, let view, let window = view.window,
                      window.firstResponder !== view else { return }
                window.makeFirstResponder(view)
            }
        }
        context.coordinator.requestedFocus = focused
        if view.string != text && !view.hasMarkedText() {
            let selection = view.selectedRange()
            view.string = text
            view.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
            // A sent reply or externally selected draft must not undo into another goal's text.
            view.undoManager?.removeAllActions()
        }
    }
    public final class Bridge: NSObject, NSTextViewDelegate {
        var parent: AttachmentTextEditor
        /// The focus binding at the last update, so focus is taken only when it turns true.
        var requestedFocus = false
        init(_ parent: AttachmentTextEditor) { self.parent = parent }
        public func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
        }
    }
}

/// The editor's scroll view; it tells its text view when it moves or resizes,
/// such as when the reply box grows as it takes focus (#193).
public final class AttachmentScrollView: NSScrollView {
    public override func setFrameSize(_ size: NSSize) {
        let changed = size != frame.size
        super.setFrameSize(size)
        if changed { (documentView as? AttachmentTextView)?.geometryChanged() }
    }
    public override func setFrameOrigin(_ origin: NSPoint) {
        let changed = origin != frame.origin
        super.setFrameOrigin(origin)
        if changed { (documentView as? AttachmentTextView)?.geometryChanged() }
    }
}

public final class AttachmentTextView: NSTextView {
    /// Counts the editor's moves while it has focus, and tells the input system
    /// once they settle (#193). macOS shows the input source's icon beside the
    /// caret when a text view takes focus; the reply box then grows upward, and
    /// without this the icon stayed where the caret had been, at the collapsed
    /// box's left edge by the sidebar. Hiding it while the box moves and showing
    /// it again afterwards puts it beside the caret.
    public private(set) var geometryNotices = 0
    private var settling: DispatchWorkItem?
    static let settleDelay = 0.25
    func geometryChanged() {
        guard window?.firstResponder === self, let context = inputContext else { return }
        if settling == nil { context.textInputClientWillStartScrollingOrZooming() }
        settling?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.settling = nil
            guard let context = self.inputContext else { return }
            context.invalidateCharacterCoordinates()
            context.textInputClientDidEndScrollingOrZooming()
            self.geometryNotices += 1
        }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
    }
    /// Returns Markdown for a pasted or dropped pasteboard's attachments and file paths.
    /// nil when it holds neither, which pastes or drops it as text.
    public var attachmentPaste: ((EditorPaste) throws -> String?)? {
        didSet { if (oldValue == nil) != (attachmentPaste == nil) { updateDragTypeRegistration() } }
    }
    public var focusChanged: ((Bool) -> Void)?
    public var escape: (() -> Bool)?
    public override func becomeFirstResponder() -> Bool {
        // A visible caret on the dark composer before the first click or keystroke (#162).
        if insertionPointColor != .textColor { insertionPointColor = .textColor }
        let result = super.becomeFirstResponder(); if result { focusChanged?(true) }; return result
    }
    public override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result {
            // A move still settling ends here: the input system no longer follows this view.
            if let work = settling { work.cancel(); settling = nil; inputContext?.textInputClientDidEndScrollingOrZooming() }
            focusChanged?(false)
        }
        return result
    }
    /// Esc normally offers completions in a text view; the composer uses it to
    /// leave the box instead. An input method's composition keeps Esc first.
    public override func doCommand(by selector: Selector) {
        let isEscape = selector == #selector(NSResponder.cancelOperation(_:))
            || (selector == #selector(NSTextView.complete(_:)) && NSApp.currentEvent.map { $0.type == .keyDown && $0.keyCode == 53 && $0.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty } == true)
        if isEscape, !hasMarkedText(), escape?() == true { return }
        super.doCommand(by: selector)
    }
    /// Tab still indents, but Shift-Tab leaves the editor like a field would; NSTextView ignores it otherwise (#132).
    public override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(sender)
    }
    fileprivate func insertAttachment(_ markdown: String) {
        insertText(markdown + "\n", replacementRange: selectedRange())
    }
    /// Returns true for a handled paste, including a surfaced import failure.
    @discardableResult public func pasteAttachments(from board: NSPasteboard, asText: Bool = false) -> Bool {
        guard isEditable else { return false }
        let paste = EditorPaste(board, draft: string, selection: selectedRange(), asText: asText)
        do {
            if let markdown = try attachmentPaste?(paste) {
                breakUndoCoalescing()
                insertAttachment(markdown)
                breakUndoCoalescing()
            } else if let text = asText ? board.string(forType: .string) : paste.markdown {
                breakUndoCoalescing()
                insertText(text, replacementRange: paste.selection)
                breakUndoCoalescing()
            } else { return false }
        } catch { /* The importing editor displays the error. */ }
        return true
    }
    public override func paste(_ sender: Any?) {
        if !pasteAttachments(from: .general) { super.paste(sender) }
    }
    public override func pasteAsPlainText(_ sender: Any?) {
        pasteAttachments(from: .general, asText: true)
    }

    // Drag and drop (#325): files from Finder and images dragged from other apps go through
    // `attachmentPaste`, as a paste does, with its limits. NSTextView alone inserted a
    // dropped file's path as text and refused images. Text dragged in or within the editor
    // is still moved or inserted as text.
    static let attachmentDragTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff]
    private func carriesAttachments(_ board: NSPasteboard) -> Bool {
        attachmentPaste != nil && isEditable && board.availableType(from: Self.attachmentDragTypes) != nil
    }
    public override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        let types = super.acceptableDragTypes
        guard attachmentPaste != nil else { return types }
        return types + Self.attachmentDragTypes.filter { !types.contains($0) }
    }
    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = super.draggingEntered(sender)
        return carriesAttachments(sender.draggingPasteboard) ? .copy : operation
    }
    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let operation = super.draggingUpdated(sender)
        return carriesAttachments(sender.draggingPasteboard) ? .copy : operation
    }
    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let board = sender.draggingPasteboard
        guard carriesAttachments(board) else { return super.performDragOperation(sender) }
        let index = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
        return dropAttachments(from: board, at: index) || super.performDragOperation(sender)
    }
    /// Inserts a dropped pasteboard's attachments at character `index` and takes focus.
    /// False when it holds no files or images (`attachmentPaste` returned nil); true when
    /// they were inserted or their import failed (it beeps; the text isn't changed).
    @discardableResult public func dropAttachments(from board: NSPasteboard, at index: Int) -> Bool {
        do {
            guard let markdown = try attachmentPaste?(EditorPaste(board, draft: string, selection: selectedRange(), isDrop: true)) else { return false }
            if window?.firstResponder !== self { window?.makeFirstResponder(self) }
            let location = min(max(0, index), (string as NSString).length)
            setSelectedRange(NSRange(location: location, length: 0))
            insertAttachment(markdown)
        } catch { NSSound.beep() }
        return true
    }
    public override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(pasteAsPlainText(_:)) { return isEditable }
        if item.action == #selector(paste(_:)), isEditable,
           NSPasteboard.general.availableType(from: [.png, .tiff, .fileURL]) != nil { return true }
        return super.validateUserInterfaceItem(item)
    }
}
