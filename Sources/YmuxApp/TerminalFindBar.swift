import AppKit

/// Local Ghostty scrollback search. Queries never enter the child process.
final class TerminalFindBar: NSView, NSSearchFieldDelegate {
    private let field = NSSearchField()
    private let count = NSTextField(labelWithString: "")
    private var total: Int?
    private var selected: Int?
    var onChange: ((String) -> Void)?
    var onNavigate: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    var hasSearchFocus: Bool {
        guard let responder = window?.firstResponder else { return false }
        return responder === field || responder === field.currentEditor() || (responder as? NSView)?.isDescendant(of: self) == true
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        field.placeholderString = "Find in terminal"
        field.setAccessibilityLabel("Find in terminal")
        field.delegate = self
        field.sendsSearchStringImmediately = true
        field.target = self; field.action = #selector(searchChanged)
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.setContentHuggingPriority(.required, for: .horizontal)
        let previous = NSButton(title: "↑", target: self, action: #selector(previousMatch))
        previous.toolTip = "Previous match (⇧Return or ⇧⌘G)"; previous.setAccessibilityLabel("Previous match")
        let next = NSButton(title: "↓", target: self, action: #selector(nextMatch))
        next.toolTip = "Next match (Return or ⌘G)"; next.setAccessibilityLabel("Next match")
        let done = NSButton(title: "Done", target: self, action: #selector(closeSearch))
        done.toolTip = "Close search (Escape)"
        for button in [previous, next, done] { button.bezelStyle = .rounded; button.controlSize = .small }
        let row = NSStackView(views: [field, count, previous, next, done])
        row.orientation = .horizontal; row.spacing = 6; row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            field.widthAnchor.constraint(greaterThanOrEqualToConstant: 80)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func begin(needle: String?, restart: Bool) {
        let changed = needle.map { !$0.isEmpty && $0 != field.stringValue } ?? false
        if changed, let needle { field.stringValue = needle }
        if restart || changed { submitQuery() }
        // Do not steal focus when a pooled surface receives a delayed callback.
        if window != nil { field.selectText(nil) }
    }
    func updateTotal(_ value: Int) { total = value >= 0 ? value : nil; updateCount() }
    func updateSelected(_ value: Int) { selected = value >= 0 ? value : nil; updateCount() }
    private func updateCount() {
        if field.stringValue.isEmpty { count.stringValue = "" }
        else if total == 0 { count.stringValue = "No matches" }
        else if let total { count.stringValue = selected.map { "\($0 + 1)/\(total)" } ?? "\(total) matches" }
        else { count.stringValue = "Searching…" }
        count.setAccessibilityLabel("Search results: \(count.stringValue)")
    }
    private func submitQuery() { total = nil; selected = nil; updateCount(); onChange?(field.stringValue) }
    func controlTextDidChange(_ obj: Notification) { submitQuery() }
    @objc private func searchChanged() {
        // NSSearchField's clear button also sends an action without text editing.
        if field.stringValue.isEmpty { submitQuery() }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) { onClose?(); return true }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onNavigate?(NSApp.currentEvent?.modifierFlags.contains(.shift) == true); return true
        }
        return false
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard hasSearchFocus, event.modifierFlags.contains(.command) else { return false }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "f": field.selectText(nil); return true
        case "g":
            guard !event.modifierFlags.contains(.option) else { return false } // ⌥⌘G opens the Goal manager page.
            onNavigate?(event.modifierFlags.contains(.shift)); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }
    @objc func findInTerminal(_ sender: Any?) { field.selectText(nil) }
    @objc func findNextInTerminal(_ sender: Any?) { onNavigate?(false) }
    @objc func findPreviousInTerminal(_ sender: Any?) { onNavigate?(true) }
    @objc private func previousMatch() { onNavigate?(true) }
    @objc private func nextMatch() { onNavigate?(false) }
    @objc private func closeSearch() { onClose?() }
}
