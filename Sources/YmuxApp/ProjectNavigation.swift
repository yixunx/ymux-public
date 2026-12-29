import SwiftUI
import AppKit
import YmuxCore
import YmuxMac

/// A separate key window keeps the workspace's field editor/terminal focus intact.
/// Unlike a sheet, ordering this panel has no presentation or dismissal transition.
@MainActor final class QuickSwitcherController: NSObject, NSWindowDelegate {
    private var panel: QuickSwitcherPanel?
    private weak var parent: NSWindow?
    private weak var previousResponder: NSResponder?
    private var previousSelection: NSRange?

    /// `recent` lists target IDs, most recent first; with an empty query they come
    /// first. Choosing a result leaves focus to `open` (it moves into the result);
    /// cancelling restores the previous focus.
    func show(parent: NSWindow, model: any WorkspaceHost, recent: [String] = [], current: String? = nil, open: @escaping (NavigationTarget) -> Void) {
        let presentation: WindowPresentation = NSApp.isActive ? .userInitiated : .automatic
        if let panel { presentation.show(panel); return }
        if !parent.isVisible { presentation.show(parent) }
        self.parent = parent
        previousResponder = parent.firstResponder
        if let editor = previousResponder as? NSTextView, editor.isFieldEditor {
            previousSelection = editor.selectedRange()
            previousResponder = (editor.delegate as? NSView) ?? previousResponder
        }
        let panel = QuickSwitcherPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 444), styleMask: [.borderless], backing: .buffered, defer: false)
        panel.title = "Find projects and goals"
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient]
        panel.delegate = self
        let host = NSHostingView(rootView: QuickSwitcherContent(model: model, recent: recent, current: current, open: { [weak self] target in
            self?.close(restoreFocus: false); open(target)
        }, close: { [weak self] in self?.close() }).preferredColorScheme(model.view.state.settings.workspaceTheme.colorScheme)
            .environment(\.workspaceTheme, model.view.state.settings.workspaceTheme))
        panel.contentView = host
        let frame = parent.frame
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        self.panel = panel
        parent.addChildWindow(panel, ordered: .above)
        presentation.show(panel)
        host.layoutSubtreeIfNeeded()
        // Set native focus synchronously, before the next keyboard event can arrive.
        if presentation.allowsKeyWindow(), let field = editableField(in: host) { panel.makeFirstResponder(field) }
    }
    func close(restoreFocus restore: Bool = true) {
        guard let panel else { return }
        let restoreFocus = panel.isKeyWindow
        self.panel = nil
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if restoreFocus {
            parent?.makeKey()
            if restore, let view = previousResponder as? NSView, view.window === parent {
                parent?.makeFirstResponder(view)
                if let range = previousSelection, let editor = parent?.firstResponder as? NSTextView { editor.setSelectedRange(range) }
            }
        }
        previousResponder = nil; previousSelection = nil; parent = nil
    }
    func windowDidResignKey(_ notification: Notification) { close() }
    var isShowing: Bool { panel != nil }
    private func editableField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { self.editableField(in: $0) }.first
    }
}
final class QuickSwitcherPanel: NSPanel {
    // A borderless panel has no close button, so AppKit otherwise disables
    // Window → Close. Resigning key runs the same cleanup as clicking away.
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performClose(_:)) { return true }
        return super.validateUserInterfaceItem(item)
    }
    override func performClose(_ sender: Any?) { close() }

    override var canBecomeKey: Bool { WindowPresentation.allowsAuxiliaryFocus }
    override var canBecomeMain: Bool { false }
}
private struct QuickSwitcherContent: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let recent: [String]
    let current: String?
    let open: (NavigationTarget) -> Void
    let close: () -> Void
    var body: some View {
        // Remote hosts' goals and agents too (step 6c), as they were when this redraws.
        QuickSwitcher(targets: RemoteHosts.shared.switcherTargets(local: workspaceView, recent: recent, current: current), open: open, close: close)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.12)))
    }
}

struct QuickSwitcher: View {
    let targets: [NavigationTarget]
    let open: (NavigationTarget) -> Void
    let close: () -> Void
    @State private var query = ""
    @State private var index = NavigationSearchIndex([])
    @State private var results: [NavigationTarget] = []
    @State private var total = 0
    @State private var selected = 0
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Go to a goal, project, agent or page", text: $query).textFieldStyle(.plain).font(.title3)
                    .onSubmit { activate() }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
            }.padding(18)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { offset, target in
                            Button { open(target) } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: target.iconSymbol).frame(width: 18).padding(.top, 2)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(target.title).font(.callout.bold()).lineLimit(2)
                                        Text(target.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer()
                                    Text(target.kindLabel).font(.caption2.weight(target.status == GoalPhase.needsYou.title ? .semibold : .regular))
                                        .foregroundStyle(target.status == GoalPhase.needsYou.title ? theme.attentionColor : Color.secondary)
                                }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(offset == selected ? Color.accentColor.opacity(0.17) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                            }.buttonStyle(.plain).id(target.id).help(target.title + "\n" + target.subtitle)
                                .accessibilityAddTraits(offset == selected ? .isSelected : [])
                        }
                        if results.isEmpty { Text("No matching goals, projects, agents or pages").foregroundStyle(.secondary).padding(30) }
                    }.padding(8)
                }.frame(height: 350)
                .onChange(of: selected) { _, value in if results.indices.contains(value) { proxy.scrollTo(results[value].id) } }
                .onChange(of: results) { _, items in if let first = items.first { proxy.scrollTo(first.id, anchor: .top) } }
            }
            Divider()
            HStack {
                Text(total > results.count ? "\(results.count) of \(total) matches · type to narrow" : "\(total) \(total == 1 ? "match" : "matches")")
                Spacer(); Text("↑↓ choose   ↵ open   esc cancel")
            }.font(.caption).foregroundStyle(.secondary).padding(12)
        }.frame(width: 600)
        .onAppear { rebuild() }
        .onChange(of: query) { _, _ in search() }
        .onChange(of: targets) { _, _ in rebuild() }
    }
    private func rebuild() { index = NavigationSearchIndex(targets); search() }
    private func search() { let match = index.search(query); results = match.targets; total = match.total; selected = 0 }
    private func move(_ delta: Int) { selected = max(0, min(results.count - 1, selected + delta)) }
    private func activate() { guard results.indices.contains(selected) else { return }; open(results[selected]) }
}
