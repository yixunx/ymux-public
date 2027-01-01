import SwiftUI
import AppKit
import YmuxCore
import YmuxMac

/// The Settings window: its pages in a sidebar with a search box, and the open page beside it (#519).
/// Changes apply at once; the text fields' last edits are saved when the window closes.
struct NextSettingsView: View {
    // Pages read through WorkspaceView, so a session update doesn't lay this out again (#510).
    let model: Coordinator
    /// The open page, which `NextSettingsWindow.show(model:tab:)` can choose (#290).
    @ObservedObject var selection: SettingsSelection
    private static let sidebarWidth: CGFloat = 220

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            SettingsSidebar(model: model, selection: selection)
                .toolbar(removing: .sidebarToggle)
                .frame(minWidth: Self.sidebarWidth)
                .navigationSplitViewColumnWidth(min: Self.sidebarWidth, ideal: Self.sidebarWidth, max: Self.sidebarWidth)
        } detail: { detail }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: NextSettingsWindow.minSize.width, maxWidth: .infinity, minHeight: NextSettingsWindow.minSize.height, maxHeight: .infinity)
        .onDisappear { model.saveUI(); Task { await model.discoverProjectsAsync() } }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            // In the title bar's place, beside the window's buttons.
            Text(SettingsPage.page(selection.tab)?.title ?? "")
                .font(.title2.weight(.semibold)).lineLimit(1).accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).frame(height: 52)
            Divider()
            ScrollViewReader { proxy in
                page.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { jump(proxy) }
                    .onChange(of: selection.jump) { jump(proxy) }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }
    @ViewBuilder private var page: some View {
        switch selection.tab {
        case .general: GeneralSettings(model: model)
        case .appearance: AppearanceSettings(model: model)
        case .shortcuts: ShortcutSettings(model: model, selection: selection)
        case .notifications: NotificationSettings(model: model)
        case .dictation: DictationSettings(model: model)
        case .models: ModelSettings(model: model, selection: selection)
        case .pane(let id): NextSettingsWindow.shared.panes.first { $0.id == id }?.content()
        case .remoteHosts: RemoteHostsSettings(selection: selection)
        case .advanced: AdvancedSettings(model: model)
        }
    }
    /// Scrolls to the setting a search result named, once its page is laid out.
    private func jump(_ proxy: ScrollViewProxy) {
        guard let anchor = selection.jump?.anchor else { return }
        DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
    }

    static func found(_ count: Int, archived: Int) -> String {
        "\(count) project\(count == 1 ? "" : "s")" + (archived > 0 ? ", \(archived) archived" : "")
    }
}

// MARK: Sidebar

private struct SettingsSidebar: View {
    let model: Coordinator
    @ObservedObject var selection: SettingsSelection
    @State private var result: String?
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            search.padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 8)
            if SettingsSearch.isEmpty(selection.search) { pages } else { results }
        }
    }
    private var search: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search", text: $selection.search).textFieldStyle(.plain).focused($searching)
                .onSubmit { if let first = found.first { open(first) } }
                .onExitCommand { selection.search = "" }
                .accessibilityIdentifier("settings-search").accessibilityLabel("Search settings")
            if !selection.search.isEmpty {
                Button { selection.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Clear the search").accessibilityLabel("Clear the search")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(searching ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.12)))
    }
    private var pages: some View {
        List(selection: Binding(get: { Optional(selection.tab) }, set: { if let tab = $0 { selection.open(tab) } })) {
            ForEach(Array(SettingsPage.groups().enumerated()), id: \.offset) { _, group in
                Section {
                    ForEach(group) { page in
                        HStack(spacing: 8) { SettingsBadge(page: page); Text(page.title).lineLimit(1) }
                            .accessibilityElement(children: .combine).tag(page.tab).accessibilityIdentifier("settings-page-" + page.title)
                    }
                }
            }
        }.listStyle(.sidebar)
    }

    private var found: [SettingsSearch.Result] { SettingsSearch.results(selection.search, settings: model.view.state.settings) }
    @ViewBuilder private var results: some View {
        let found = found
        if found.isEmpty {
            Text("No settings match “\(selection.search)”").foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.top, 24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            List(selection: Binding(get: { result }, set: { id in if let hit = found.first(where: { $0.id == id }) { open(hit) } })) {
                ForEach(found) { hit in
                    HStack(spacing: 8) {
                        SettingsBadge(page: hit.page)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(hit.title).lineLimit(2)
                            if hit.title != hit.page.title { Text(hit.page.title).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                    .accessibilityElement(children: .combine).tag(hit.id).accessibilityIdentifier("settings-result-" + hit.title)
                }
            }.listStyle(.sidebar)
        }
    }
    private func open(_ hit: SettingsSearch.Result) {
        result = hit.id
        selection.open(hit.page.tab, anchor: hit.anchor, shortcuts: hit.shortcuts)
    }
}

/// A page's symbol, white on its color, as in System Settings.
struct SettingsBadge: View {
    let page: SettingsPage
    var body: some View {
        Image(systemName: page.symbol).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(page.tint.gradient, in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: Pages

/// `pane` is a page that an optional part of the app adds, by its `SettingsPane.id`.
enum SettingsTab: Hashable { case general, appearance, shortcuts, notifications, dictation, models, pane(String), remoteHosts, advanced }

/// A setting the search box finds. `anchor` is the `id` of a view on its page, which a click scrolls to.
package struct SettingsEntry: Sendable {
    let title: String, keywords: String, anchor: String?
    package init(_ title: String, _ keywords: String = "", anchor: String? = nil) { self.title = title; self.keywords = keywords; self.anchor = anchor }
}

/// A Settings page from a part of the app that a build can leave out (`AppExtensions`, #310):
/// Phone, in builds with phone access. It sits after Models.
package struct SettingsPane: Identifiable {
    package let id: String
    let title: String, systemImage: String, tint: Color, keywords: String, entries: [SettingsEntry]
    let content: () -> AnyView
    package init(id: String, title: String, systemImage: String, tint: Color = .gray, keywords: String = "", entries: [SettingsEntry] = [], content: @escaping () -> AnyView) {
        self.id = id; self.title = title; self.systemImage = systemImage; self.tint = tint; self.keywords = keywords; self.entries = entries; self.content = content
    }
}

/// A page's place in the sidebar and what the search box finds on it.
struct SettingsPage: Identifiable {
    let tab: SettingsTab, title: String, symbol: String, tint: Color, keywords: String, entries: [SettingsEntry]
    var id: SettingsTab { tab }

    @MainActor static func groups(_ panes: [SettingsPane]? = nil) -> [[SettingsPage]] {
        let panes = panes ?? NextSettingsWindow.shared.panes
        return [[general, appearance, shortcuts, notifications, dictation],
         [models] + panes.map { SettingsPage(tab: .pane($0.id), title: $0.title, symbol: $0.systemImage, tint: $0.tint, keywords: $0.keywords, entries: $0.entries) } + [remoteHosts],
         [advanced]]
    }
    @MainActor static func page(_ tab: SettingsTab) -> SettingsPage? { groups().joined().first { $0.tab == tab } }

    private static let general = SettingsPage(tab: .general, title: "General", symbol: "gearshape.fill", tint: .gray, keywords: "", entries: [
        .init("Projects folder", "directory root workspace location", anchor: "projects"),
        .init("Tidy Up Projects", "old archive clean", anchor: "projects"),
        .init("Repository folders", "git clones repos worktree antigravity sandbox", anchor: "repositories"),
        .init("Goal manager's home", "project", anchor: "managerHome"),
        .init("Fresh lead threshold", "background goals context tokens", anchor: "backgroundGoals"),
    ])
    private static let appearance = SettingsPage(tab: .appearance, title: "Appearance", symbol: "paintpalette.fill", tint: .blue, keywords: "look display", entries: [
        .init("App icon", "dock paper monogram", anchor: "appIcon"),
        .init("Focused pane", "highlight the focused pane subtle header tint outline off keyboard focus", anchor: "focus"),
        .init("Theme", "colors dark light mode custom", anchor: "theme"),
        .init("Theme files", "json folder custom agent", anchor: "themeFiles"),
        .init("Discussion font size", "text bigger smaller", anchor: "textSize"),
        .init("Terminal font size", "text bigger smaller", anchor: "textSize"),
        .init("Discussion maximum width", "layout", anchor: "discussionLayout"),
    ])
    private static let shortcuts = SettingsPage(tab: .shortcuts, title: "Keyboard Shortcuts", symbol: "keyboard.fill", tint: .indigo, keywords: "keys keybindings hotkeys bindings", entries: [
        .init("Global hotkey", "shortcut any app front show hide system-wide", anchor: "globalHotkey"),
    ])
    private static let notifications = SettingsPage(tab: .notifications, title: "Notifications", symbol: "bell.badge.fill", tint: .red, keywords: "alerts", entries: [
        .init("Goal notifications", "alerts banners sounds"),
        .init("Only notify me about requests and problems", "alerts quiet"),
    ])
    private static let dictation = SettingsPage(tab: .dictation, title: "Dictation", symbol: "mic.fill", tint: .orange, keywords: "voice speech", entries: [
        .init("Send dictated text", "dictation voice speech reply"),
        .init("Dictation apps", "bundle id handy voice", anchor: "dictationApps"),
    ])
    private static let models = SettingsPage(tab: .models, title: "Models", symbol: "cpu.fill", tint: .purple, keywords: "providers codex claude pi antigravity", entries: [
        .init("Show usage limits", "remaining quota reset weekly", anchor: "usageLimits"),
        .init("Default model and effort", "reasoning", anchor: "defaultModel"),
        .init("Allowed models and efforts", "enable disable reasoning providers codex claude pi antigravity", anchor: "allowedModels"),
        .init("Terminal or Chat UI for new agents", "open in default panel codex claude code pi", anchor: "agentInterface"),
        .init("Refresh capabilities", "reload catalog models", anchor: "allowedModels"),
    ])
    private static let remoteHosts = SettingsPage(tab: .remoteHosts, title: "Remote Hosts", symbol: "server.rack", tint: .teal, keywords: "server ssh coder linux", entries: [
        .init("Add a remote host", "server ssh coder connect command"),
        .init("Install or update ymuxd", "server upgrade version"),
        .init("Refresh a host's models", "server reload"),
    ])
    private static let advanced = SettingsPage(tab: .advanced, title: "Advanced", symbol: "wrench.and.screwdriver.fill", tint: .gray, keywords: "", entries: [
        .init("Command-line tools", "path executable codex claude code antigravity agy pi cli binary", anchor: "tools"),
        .init("Codex client identity", "originator name", anchor: "codexIdentity"),
        .init("Restart Codex", "service app-server update version", anchor: "restartCodex"),
        .init("Hibernate idle agents", "memory sleep ram process hibernation", anchor: "memory"),
        .init("Auto-approve Antigravity tool calls", "antigravity agy permission sandbox unsandboxed approval rules auto approve", anchor: "agyApprovalRules"),
        .init("Antigravity approval rules", "antigravity agy permission sandbox unsandboxed approval rules auto approve", anchor: "agyApprovalRules"),
    ])
}

/// What the sidebar's search box finds: pages, settings on them, and keyboard shortcuts.
enum SettingsSearch {
    struct Result: Identifiable {
        let page: SettingsPage, title: String, anchor: String?
        /// Opens the Keyboard Shortcuts page with this in its own search field.
        var shortcuts: String?
        var id: String { page.title + "/" + (shortcuts == nil ? title : "shortcuts") }
    }
    static func isEmpty(_ text: String) -> Bool { text.allSatisfy(\.isWhitespace) }

    /// Every word must be in the name or keywords. Names that start with the text come first, then other names, then keywords.
    @MainActor static func results(_ text: String, settings: YmuxCore.Settings, pages: [SettingsPage]? = nil) -> [Result] {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let query = words.joined(separator: " ")
        func rank(_ title: String, _ keywords: String) -> Int? {
            let title = title.lowercased(), all = title + " " + keywords.lowercased()
            guard words.allSatisfy(all.contains) else { return nil }
            return title.hasPrefix(query) ? 0 : words.allSatisfy(title.contains) ? 1 : 2
        }
        var ranked: [(rank: Int, result: Result)] = []
        for page in pages ?? Array(SettingsPage.groups().joined()) {
            if let rank = rank(page.title, page.keywords) { ranked.append((rank, Result(page: page, title: page.title, anchor: nil))) }
            for entry in page.entries {
                if let rank = rank(entry.title, entry.keywords) { ranked.append((rank, Result(page: page, title: entry.title, anchor: entry.anchor))) }
            }
            if page.tab == .shortcuts {
                let count = ShortcutRow.matching(.text(text), in: ShortcutRow.all(settings)).count
                if count > 0 { ranked.append((2, Result(page: page, title: "\(count) shortcut\(count == 1 ? "" : "s") for “\(text.trimmingCharacters(in: .whitespaces))”", anchor: nil, shortcuts: text))) }
            }
        }
        return ranked.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.result)
    }
}

// MARK: Window

/// What stays while the Settings window is open, whichever page shows.
@MainActor final class SettingsSelection: ObservableObject {
    struct Jump: Equatable { let anchor: String?, count: Int }
    @Published var tab = SettingsTab.general
    @Published var search = ""
    /// Where the last search result pointed; the count makes a repeated click scroll again.
    @Published private(set) var jump: Jump?
    /// Text for the Keyboard Shortcuts page's search field, which takes it.
    @Published var shortcutSearch: String?
    @Published var modelProvider = AgentProvider.codex
    @Published var refreshingModels = false
    @Published var modelResults: [HostModelRefreshResult] = []
    /// Work on remote hosts, by host ID: an install goes on, and keeps its log, while another page shows.
    private var hostWork: [String: RemoteHostWork] = [:]

    func open(_ tab: SettingsTab, anchor: String? = nil, shortcuts: String? = nil) {
        if let shortcuts { shortcutSearch = shortcuts }
        if tab == .models, anchor == "agentInterface", !modelProvider.canUsePanel { modelProvider = .codex }
        if self.tab != tab { self.tab = tab }
        jump = anchor.map { Jump(anchor: $0, count: (jump?.count ?? 0) + 1) }
    }
    func work(on host: String) -> RemoteHostWork {
        if let work = hostWork[host] { return work }
        let work = RemoteHostWork(); hostWork[host] = work
        return work
    }
    /// The window closed: the next one starts without old results, and work under way keeps going.
    func closed() {
        search = ""; jump = nil; shortcutSearch = nil
        if !refreshingModels { modelResults = [] }
        hostWork = hostWork.filter { $0.value.busy }
    }
}

/// Hosts Settings in its own window, as Mac apps do.
@MainActor final class NextSettingsWindow: NSObject, NSWindowDelegate {
    static let shared = NextSettingsWindow()
    static let minSize = NSSize(width: 760, height: 480)
    /// Pages from optional parts of the app (`AppExtensions`); set at launch.
    var panes: [SettingsPane] = []
    private var window: NSWindow?
    private let selection = SettingsSelection()
    /// Shows Settings, on `tab` when given (the Remote hosts popover opens Remote Hosts, #290).
    func show(model: Coordinator, tab: SettingsTab? = nil, presentation: WindowPresentation = .automatic) {
        if let tab { selection.search = ""; selection.open(tab) }
        if window == nil {
            let w = AuxiliaryWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 660), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            // The page draws its own title; this one names the window in the Window menu and to VoiceOver.
            w.title = "Settings"; w.titleVisibility = .hidden; w.titlebarAppearsTransparent = true
            // An empty toolbar gives the title bar the height the page's title needs.
            w.toolbar = NSToolbar(identifier: "ymux.settings"); w.toolbarStyle = .unified; w.toolbar?.showsBaselineSeparator = false
            w.isReleasedWhenClosed = false; w.delegate = self
            w.contentView = nil
            w.contentMinSize = Self.minSize
            w.contentMaxSize = NSSize(width: 1200, height: CGFloat.greatestFiniteMagnitude)
            w.center(); window = w
        }
        if let window, window.contentView == nil {
            let content = NSHostingView(rootView: NextSettingsView(model: model, selection: selection))
            // A page's ideal size must not resize the window when switching pages.
            content.sizingOptions = [.minSize]
            window.contentView = content
        }
        presentation.show(window)
    }
    func windowWillClose(_ notification: Notification) {
        // Keep the frame and page, but drop every SwiftUI observer. A retained,
        // closed NSWindow otherwise keeps redrawing Models on each state change (#341).
        window?.contentView = nil
        selection.closed()
    }
}
