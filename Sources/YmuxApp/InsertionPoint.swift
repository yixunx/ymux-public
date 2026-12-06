import AppKit
import ObjectiveC

/// The system caret follows the macOS accent colour (blue by default), which is
/// hard to see on the workspace's dark surfaces (#162). Text views in ymux use
/// the text colour instead: near-white on dark backgrounds, black on light ones.
/// A text view places its caret by changing its selection, so applying the colour
/// then covers SwiftUI text editors, text fields' shared field editor and the
/// reply composer alike.
///
/// SwiftUI also sets a `TextEditor`'s caret to the tint (the theme's accent)
/// each time it updates the view, which turned the caret from the text colour
/// to the accent at the first keystroke (#199). Setting the tint itself would
/// also recolour the selection highlight, so instead every caret colour set on
/// a text view becomes the text colour.
@MainActor enum InsertionPoint {
    static let color = NSColor.textColor
    static func install() {
        enforceColor()
        NotificationCenter.default.addObserver(forName: NSTextView.didChangeSelectionNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { if let view = note.object as? NSTextView { apply(view) } }
        }
    }
    static func apply(_ view: NSTextView) {
        if view.insertionPointColor != color { view.insertionPointColor = color }
    }

    private static var enforced = false
    /// Replaces `-[NSTextView setInsertionPointColor:]` so any colour set (by
    /// SwiftUI or AppKit) is stored as `color`.
    private static func enforceColor() {
        guard !enforced else { return }
        enforced = true
        let selector = #selector(setter: NSTextView.insertionPointColor)
        guard let method = class_getInstanceMethod(NSTextView.self, selector) else { return }
        typealias Setter = @convention(c) (NSTextView, Selector, NSColor?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let replacement: @convention(block) (NSTextView, NSColor?) -> Void = { view, _ in original(view, selector, NSColor.textColor) }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
