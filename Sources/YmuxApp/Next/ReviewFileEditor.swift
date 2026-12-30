import AppKit
import SwiftUI
import YmuxCore

/// A native sheet leaves the guide pinned and keeps its diff and scroll position.
struct ReviewFileEditor: View {
    @Environment(\.workspaceTheme) private var theme
    @State private var edit: ReviewFileEdit
    @State private var text: String
    @State private var editorID = UUID()
    @State private var busy = false
    @State private var problem: String?
    @State private var confirmation: Confirmation?
    let worktree: String?
    let saveFile: (ReviewFileEdit, String) async throws -> ReviewFileSaveResult
    let reloadFile: (ReviewFileEdit) async throws -> ReviewFileEdit
    let finish: (String?) -> Void
    let close: () -> Void

    private enum Confirmation {
        case discard
        case conflict(ReviewFileEdit)

        var title: String {
            switch self {
            case .discard: "Discard unsaved edits?"
            case .conflict: "File changed on disk"
            }
        }
    }

    init(edit: ReviewFileEdit, worktree: String?, save: @escaping (ReviewFileEdit, String) async throws -> ReviewFileSaveResult,
         reload: @escaping (ReviewFileEdit) async throws -> ReviewFileEdit, finish: @escaping (String?) -> Void, close: @escaping () -> Void) {
        self.worktree = worktree
        _edit = State(initialValue: edit)
        _text = State(initialValue: edit.text)
        saveFile = save
        reloadFile = reload
        self.finish = finish
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(edit.path).font(.system(.headline, design: .monospaced)).textSelection(.enabled)
                .contextMenu { FinderReveal.button(FinderReveal.reviewFile(edit.path, in: worktree)) }
            ReviewFileText(text: $text, openingLine: edit.line ?? 1, theme: theme, editable: !busy)
                .id(editorID)
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary) }
                .clipShape(RoundedRectangle(cornerRadius: 5))
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(theme.attentionColor)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction).disabled(busy)
                Button("Save") { save(edit) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(busy || !edit.isChanged(text))
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 760, minHeight: 340, idealHeight: 490)
        .interactiveDismissDisabled()
        .alert(confirmation?.title ?? "", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { choice in
            switch choice {
            case .discard:
                Button("Discard Edits", role: .destructive, action: close)
                Button("Keep Editing", role: .cancel) {}
            case .conflict(let current):
                Button("Reload from Disk") { reload(current) }
                Button("Overwrite", role: .destructive) { save(current) }
                Button("Keep Editing", role: .cancel) {}
            }
        } message: { choice in
            switch choice {
            case .discard: Text("Your edits to \(edit.path) will be lost.")
            case .conflict: Text("Reloading discards your editor changes. Overwrite saves your text over the version you were just warned about.")
            }
        }
    }

    private func cancel() {
        if edit.isChanged(text) { confirmation = .discard }
        else { close() }
    }

    private func save(_ original: ReviewFileEdit) {
        busy = true; problem = nil
        let edited = text
        Task {
            defer { busy = false }
            do {
                switch try await saveFile(original, edited) {
                case .unchanged: finish(nil)
                case .saved(let error): finish(error)
                case .conflict(let current): confirmation = .conflict(current)
                case .rangeConflict: problem = "The file changed on disk. Reopen the editor to continue."
                }
            } catch { problem = error.localizedDescription }
        }
    }

    private func reload(_ current: ReviewFileEdit) {
        busy = true; problem = nil
        Task {
            defer { busy = false }
            do {
                let reloaded = try await reloadFile(current)
                edit = reloaded
                text = reloaded.text
                editorID = UUID()
            } catch { problem = error.localizedDescription }
        }
    }
}

private struct ReviewFileText: NSViewRepresentable {
    @Binding var text: String
    let openingLine: Int
    let theme: WorkspaceTheme
    let editable: Bool

    func makeCoordinator() -> Delegate { Delegate(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let editor = ReviewFileTextView(frame: scroll.bounds)
        editor.setAccessibilityLabel("File contents")
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = true
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.containerSize = editor.maxSize
        editor.textContainerInset = NSSize(width: 10, height: 8)
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.string = text
        editor.openingLine = openingLine
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        let foreground = NSColor(themeHex: theme.color(.text))
        editor.backgroundColor = NSColor(themeHex: theme.code)
        if editor.textColor != foreground { editor.textColor = foreground }
        editor.insertionPointColor = foreground
        editor.isEditable = editable
    }

    final class Delegate: NSObject, NSTextViewDelegate {
        @Binding var text: String
        init(text: Binding<String>) { _text = text }

        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { text = editor.string }
        }
    }
}

final class ReviewFileTextView: NSTextView {
    var openingLine: Int?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let line = openingLine else { return }
        openingLine = nil
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
            var current = 1, start = 0
            for (index, codeUnit) in self.string.utf16.enumerated() {
                if current == line { break }
                if codeUnit == 10 { current += 1; start = index + 1 }
            }
            let range = NSRange(location: start, length: 0)
            self.setSelectedRange(range)
            self.scrollRangeToVisible(range)
        }
    }

    /// The app's Edit > Find items usually target the review's WebKit page.
    /// With the sheet open, route them to AppKit's text find bar.
    static func find(_ action: NSTextFinder.Action, in window: NSWindow?) -> Bool {
        guard let window,
              let content = (window.attachedSheet ?? window).contentView,
              let editor = WorkspaceKeyboard.descendants(content).compactMap({ $0 as? Self }).first else { return false }
        let command = NSMenuItem()
        command.tag = action.rawValue
        editor.performTextFinderAction(command)
        return true
    }
}
