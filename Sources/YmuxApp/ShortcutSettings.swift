import AppKit
import SwiftUI
import YmuxCore

/// Settings → Keyboard Shortcuts (#519): every shortcut by where it's used, searched by name or by pressing
/// it, and changed by clicking it.
struct ShortcutSettings: View {
    let model: Coordinator
    @ObservedObject var selection: SettingsSelection
    let paneHighlight: PaneHighlight
    @StateObject private var recorder: ShortcutRecorder
    @ObservedObject private var hotkey = GlobalHotkeyController.shared
    @State private var resettingAll = false
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(model: Coordinator, selection: SettingsSelection, paneHighlight: PaneHighlight, recorder: ShortcutRecorder? = nil) {
        self.model = model; self.selection = selection; self.paneHighlight = paneHighlight
        _recorder = StateObject(wrappedValue: recorder ?? ShortcutRecorder(model: model))
    }

    private var settings: YmuxCore.Settings { model.view.state.settings }
    private var customized: Bool { !settings.shortcuts.customized.isEmpty || settings.hotkey.combo != GlobalHotkey.default.combo }

    var body: some View {
        let settings = settings, query = recorder.query
        let all = ShortcutRow.all(settings), rows = ShortcutRow.matching(query, in: all)
        let clashes = settings.shortcutClashes()
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                search
                Button("Reset All to Defaults…") { resettingAll = true }.disabled(!customized).accessibilityIdentifier("shortcuts-reset-all")
            }.frame(maxWidth: SettingsCard.maxWidth).padding(.horizontal, 20).padding(.vertical, 12)
            Divider()
            ScrollView {
                // A grouped Form builds all of its hundred rows at once, on opening and for each letter typed in the search.
                LazyVStack(alignment: .leading, spacing: 0) {
                    let hotkeyRow = rows.first { $0.group == nil }
                    if query.isEmpty {
                        SettingsCard.header("Global hotkey").id("globalHotkey")
                        SettingsCard.toggle("Bring ymux to the front from any app", isOn: Binding(get: { settings.hotkey.enabled }, set: recorder.setHotkeyEnabled))
                            .accessibilityIdentifier("global-hotkey-enabled").settingsCard(first: true, last: false)
                    } else if hotkeyRow != nil { SettingsCard.header("Global hotkey") }
                    if let hotkeyRow {
                        VStack(alignment: .leading, spacing: 6) {
                            ShortcutRowView(row: hotkeyRow, title: query.isEmpty ? "Shortcut" : nil, settings: settings, clashes: clashes[.globalHotkey] ?? [], recorder: recorder)
                            if settings.hotkey.enabled, let failure = hotkey.failure { ShortcutWarning(text: failure) }
                        }.settingsCard(first: !query.isEmpty, last: true)
                    }
                    if query.isEmpty {
                        SettingsCard.note("Works from any app; press it again with ymux in front to hide ymux. Use ⌃, or ⌘ with ⌥. No extra macOS permission is needed.")
                        SettingsCard.header("Focus").id("focus")
                        SettingsCard.toggle("Highlight the focused pane", isOn: paneHighlight.$enabled).settingsCard(first: true, last: true)
                        SettingsCard.note("Outlines the sidebar, page or agent panel that has the keyboard, which the Go shortcuts below move.")
                    }
                    ForEach(ShortcutGroup.allCases, id: \.self) { group in
                        let rows = rows.filter { $0.group == group }
                        if !rows.isEmpty {
                            SettingsCard.header(group.rawValue)
                            ForEach(rows) { row in
                                ShortcutRowView(row: row, settings: settings, clashes: row.target.flatMap { clashes[$0] } ?? [], recorder: recorder)
                                    .settingsCard(first: row.id == rows.first?.id, last: row.id == rows.last?.id)
                            }
                        }
                    }
                    if rows.isEmpty { Text(noMatch).foregroundStyle(.secondary).padding(.top, 20).settingsCardWidth() }
                    else if query.isEmpty { SettingsCard.note("Shortcuts with a lock are fixed by macOS or by the list, menu or dialog they work in.") }
                }
                .padding(.bottom, 20)
            }
            .background(Color.white.opacity(colorScheme == .light ? 0.3 : 0))
        }
        .background(HostWindowReader { [weak recorder] in recorder?.window = $0 })
        .onAppear(perform: takeSearch)
        .onChange(of: selection.shortcutSearch) { takeSearch() }
        .onDisappear { recorder.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if let window = recorder.window, note.object as? NSWindow === window, !resettingAll { recorder.stop() }
        }
        .alert("Reset all keyboard shortcuts?", isPresented: $resettingAll) {
            Button("Cancel", role: .cancel) {}
            Button("Reset All", role: .destructive) { recorder.resetAll() }
        } message: { Text("Every shortcut goes back to its default, including the global hotkey's keys. This can't be undone.") }
    }

    private var noMatch: String {
        if case .keys(let combo) = recorder.query { return "Nothing uses \(combo.display)." }
        return "No shortcuts match “\(recorder.text)”."
    }
    /// A search from the sidebar.
    private func takeSearch() {
        guard let text = selection.shortcutSearch else { return }
        recorder.stop(); recorder.text = text
        selection.shortcutSearch = nil
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            if recorder.capturing {
                if let combo = recorder.captured { KeyCaps(combo: combo).accessibilityIdentifier("shortcut-captured") }
                Text(recorder.captured == nil ? "Press the keys to search for" : "Press other keys, or Esc twice to leave")
                    .foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField("Search", text: $recorder.text, prompt: Text("Search by name or keys (cmd+k)")).textFieldStyle(.plain)
                    .focused($searching).onExitCommand { recorder.clearSearch() }
                    .accessibilityIdentifier("shortcut-search").accessibilityLabel("Search shortcuts")
            }
            if recorder.captured != nil || !recorder.text.isEmpty {
                Button { recorder.clearSearch() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Clear the search").accessibilityLabel("Clear the search").accessibilityIdentifier("shortcut-search-clear")
            }
            Button { searching = false; recorder.toggleCapture() } label: {
                Image(systemName: "keyboard").foregroundStyle(recorder.capturing ? Color.white : .secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(recorder.capturing ? Color.accentColor : Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .help(recorder.capturing ? "Search by name again" : "Search by pressing keys")
            .accessibilityLabel("Search by pressing keys").accessibilityAddTraits(recorder.capturing ? [.isToggle, .isSelected] : .isToggle)
            .accessibilityIdentifier("shortcut-capture")
        }
        .frame(minHeight: 22)
        .padding(.leading, 9).padding(.trailing, 5).padding(.vertical, 4)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(recorder.capturing || searching ? Color.accentColor : Color.primary.opacity(0.14)))
    }
}

/// One action: its name, where it works, its shortcut to click, and what went wrong with a new one.
private struct ShortcutRowView: View {
    let row: ShortcutRow
    var title: String?
    let settings: YmuxCore.Settings
    let clashes: [ShortcutConflict]
    @ObservedObject var recorder: ShortcutRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title ?? row.title).fixedSize(horizontal: false, vertical: true)
                    if title == nil, let scope = row.scope.title { Text(scope).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 12)
                if let target = row.target { editable(target) } else { fixed }
            }
            if let target = row.target {
                if let pending = recorder.pending, pending.target == target { conflict(pending) }
                else if let problem = recorder.problem, problem.target == target { ShortcutWarning(text: problem.text) }
                else if !clashes.isEmpty, recorder.target != target { ShortcutWarning(text: "Also used by \(clashes.map(\.name).formatted(.list(type: .and))). Only one of them gets the keys.") }
            }
        }.padding(.vertical, 1)
    }

    @ViewBuilder private func editable(_ target: ShortcutTarget) -> some View {
        let recording = recorder.target == target, changed = isChanged(target), off = target == .globalHotkey && !settings.hotkey.enabled
        Button { recorder.reset(target) } label: { Image(systemName: "arrow.uturn.backward") }
            .buttonStyle(.borderless).frame(width: 20)
            .opacity(changed ? 1 : 0).disabled(!changed).accessibilityHidden(!changed)
            .help("Reset to " + (defaultKeys(target) ?? "no shortcut")).accessibilityLabel("Reset \(row.title)")
            .accessibilityIdentifier("shortcut-reset-" + row.id)
        Button { recorder.record(target) } label: {
            Group {
                if recording { Text(recorder.held.isEmpty ? "Type a shortcut…" : recorder.held + "…").foregroundStyle(Color.accentColor) }
                else if let combo = row.combos.first { KeyCaps(combo: combo).opacity(off ? 0.5 : 1) }
                else { Text("None").foregroundStyle(.tertiary) }
            }
            .frame(minWidth: 64, minHeight: 20).padding(.horizontal, 6).padding(.vertical, 2)
            .background(recording ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(recording ? Color.accentColor : Color.primary.opacity(0.14), lineWidth: recording ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help(recording ? "Esc cancels; Delete removes the shortcut" : "Click to change this shortcut")
        .accessibilityLabel("Shortcut for \(row.title)")
        .accessibilityValue(recording ? "Recording" : (row.combos.first?.display ?? "None") + (off ? ", off" : ""))
        .accessibilityIdentifier("shortcut-" + row.id)
    }
    private var fixed: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill").font(.caption).foregroundStyle(.tertiary).frame(width: 20)
            HStack(spacing: 6) {
                if row.combos.count > 4, let first = row.combos.first, let last = row.combos.last { KeyCaps(combo: first); Text("–").foregroundStyle(.secondary); KeyCaps(combo: last) }
                else { ForEach(Array(row.combos.enumerated()), id: \.offset) { KeyCaps(combo: $0.element) } }
            }
        }
        .help("This shortcut can't be changed")
        .accessibilityElement(children: .ignore).accessibilityLabel(row.combos.map(\.display).joined(separator: ", ") + ", can't be changed")
    }

    private func conflict(_ pending: ShortcutRecorder.Pending) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ShortcutWarning(text: pending.fixed.map { "\(pending.combo.display) is “\($0)”, which can't be changed. Choose another shortcut." }
                            ?? "\(pending.combo.display) is already used by \(pending.conflicts.map(\.name).formatted(.list(type: .and))). Replacing leaves \(pending.conflicts.count == 1 ? "it" : "them") without a shortcut.")
            Spacer(minLength: 8)
            Button("Cancel") { recorder.cancel() }.accessibilityIdentifier("shortcut-conflict-cancel")
            if pending.canReplace { Button("Replace") { recorder.replace() }.buttonStyle(.borderedProminent).accessibilityIdentifier("shortcut-conflict-replace") }
        }
        .controlSize(.small).padding(8)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
    }
    private func isChanged(_ target: ShortcutTarget) -> Bool {
        switch target {
        case .action(let action): settings.shortcuts.isCustomized(action)
        case .globalHotkey: settings.hotkey.combo != GlobalHotkey.default.combo
        }
    }
    private func defaultKeys(_ target: ShortcutTarget) -> String? {
        switch target {
        case .action(let action): action.defaultCombo?.display
        case .globalHotkey: GlobalHotkey.default.display
        }
    }
}

private struct ShortcutWarning: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }.font(.callout)
    }
}

/// A shortcut as the caps on its keys.
struct KeyCaps: View {
    let combo: KeyCombo
    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(combo.pieces.enumerated()), id: \.offset) { _, piece in
                Text(piece).font(.system(size: 12, weight: .medium))
                    .frame(minWidth: 11).padding(.horizontal, 4).padding(.vertical, 1.5)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.2)))
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel(combo.display)
    }
}

private extension ShortcutConflict {
    var name: String {
        switch self {
        case .target(let target): "“\(target.title)”" + (target.scope.title.map { " (\($0.prefix(1).lowercased() + $0.dropFirst()))" } ?? "")
        case .fixed(let name): "“\(name)”"
        }
    }
}

/// The look of a grouped Form's sections, row by row, for a page too long for a Form.
private enum SettingsCard {
    static let maxWidth: CGFloat = 700
    static func header(_ title: String) -> some View {
        Text(title).font(.headline).padding(.leading, 10).padding(.top, 24).padding(.bottom, 9).settingsCardWidth().accessibilityAddTraits(.isHeader)
    }
    static func note(_ text: String) -> some View { SettingsNote(text).padding(.top, 9).settingsCardWidth() }
    static func toggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) { Text(title).frame(maxWidth: .infinity, alignment: .leading) }.toggleStyle(.switch).controlSize(.mini)
    }
    /// A card's outline around one of its rows, open toward its neighbors.
    struct Outline: Shape {
        let first: Bool, last: Bool
        func path(in rect: CGRect) -> Path {
            let r: CGFloat = 6, rect = rect.insetBy(dx: 0.5, dy: 0)
            let top = first ? rect.minY + 0.5 : rect.minY, bottom = last ? rect.maxY - 0.5 : rect.maxY
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: last ? bottom - r : bottom))
            path.addLine(to: CGPoint(x: rect.minX, y: first ? top + r : top))
            if first {
                path.addArc(tangent1End: CGPoint(x: rect.minX, y: top), tangent2End: CGPoint(x: rect.minX + r, y: top), radius: r)
                path.addArc(tangent1End: CGPoint(x: rect.maxX, y: top), tangent2End: CGPoint(x: rect.maxX, y: top + r), radius: r)
            } else { path.move(to: CGPoint(x: rect.maxX, y: top)) }
            path.addLine(to: CGPoint(x: rect.maxX, y: last ? bottom - r : bottom))
            if last {
                path.addArc(tangent1End: CGPoint(x: rect.maxX, y: bottom), tangent2End: CGPoint(x: rect.maxX - r, y: bottom), radius: r)
                path.addArc(tangent1End: CGPoint(x: rect.minX, y: bottom), tangent2End: CGPoint(x: rect.minX, y: bottom - r), radius: r)
            }
            return path
        }
    }
}

private extension View {
    func settingsCardWidth() -> some View {
        frame(maxWidth: SettingsCard.maxWidth, alignment: .leading).padding(.horizontal, 20).frame(maxWidth: .infinity)
    }
    func settingsCard(first: Bool, last: Bool) -> some View {
        let corners = RectangleCornerRadii(topLeading: first ? 6 : 0, bottomLeading: last ? 6 : 0, bottomTrailing: last ? 6 : 0, topTrailing: first ? 6 : 0)
        return padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .overlay(alignment: .bottom) { if !last { Color.primary.opacity(0.055).frame(height: 1).padding(.horizontal, 10) } }
            .background(Color.primary.opacity(0.02), in: UnevenRoundedRectangle(cornerRadii: corners))
            .overlay(SettingsCard.Outline(first: first, last: last).stroke(Color.primary.opacity(0.1), lineWidth: 1))
            .settingsCardWidth()
    }
}

/// The window a view is in, for the keys it takes.
private struct HostWindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    final class Probe: NSView {
        var found: (NSWindow?) -> Void = { _ in }
        override func viewDidMoveToWindow() { found(window) }
    }
    func makeNSView(context: Context) -> Probe { let view = Probe(); view.found = found; return view }
    func updateNSView(_ view: Probe, context: Context) { view.found = found }
}
