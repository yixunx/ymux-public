import SwiftUI
import Combine
import AppKit
import YmuxCore
import YmuxMac

/// A standard Settings window: one concern per tab, applied when the window closes.
struct NextSettingsView: View {
    // AppKit keeps visited tabs alive. Read through WorkspaceView so a session
    // update doesn't invalidate the tab layout or any of those pages (#510).
    let model: Coordinator
    /// The open tab, which `NextSettingsWindow.show(model:tab:)` can choose (#290).
    @ObservedObject var selection: SettingsSelection
    @State private var tidyingProjects = false
    var paneHighlight = PaneHighlight()
    var body: some View {
        TabView(selection: $selection.tab) {
            general.frame(maxWidth: 640).tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
            ModelSettings(model: model, refreshing: $selection.refreshingModels, provider: $selection.modelProvider).padding(20).tabItem { Label("Models", systemImage: "cpu") }.tag(SettingsTab.models)
            Form {
                Section("App icon") { AppIconSettings(model: model) }
                Section("Keyboard navigation") {
                    Toggle("Highlight the focused pane", isOn: paneHighlight.$enabled)
                }
                Section("Colors") { ThemeSettings(model: model) }
                Section("Text size") { FontSizeSettings(model: model) }
                Section("Discussion layout") { DiscussionWidthSettings(model: model) }
            }.formStyle(.grouped).frame(maxWidth: 640).tabItem { Label("Appearance", systemImage: "paintpalette") }.tag(SettingsTab.appearance)
            ForEach(NextSettingsWindow.shared.panes) { pane in pane.content().frame(maxWidth: 640).tabItem { Label(pane.title, systemImage: pane.systemImage) }.tag(SettingsTab.pane(pane.id)) }
            RemoteHostsSettings().frame(maxWidth: 640).tabItem { Label("Remote hosts", systemImage: "server.rack") }.tag(SettingsTab.remoteHosts)
            advanced.frame(maxWidth: 640).tabItem { Label("Advanced", systemImage: "wrench.and.screwdriver") }.tag(SettingsTab.advanced)
        }
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .onDisappear { model.saveUI(); Task { await model.discoverProjectsAsync() } }
    }
    private var view: WorkspaceView { model.view }
    private var general: some View {
        Form {
            Section {
                LabeledContent("Projects folder") {
                    HStack {
                        Text(view.state.settings.projectRoot).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("Choose…") { chooseProjectRoot(model) }
                    }
                }
                LabeledContent("Found") {
                    Text(view.discoveringProjects ? "Looking…" : view.projectDiscoveryError ?? Self.found(view.projects.count, archived: view.archivedCatalogProjects.count)).foregroundStyle(view.projectDiscoveryError == nil ? .secondary : Color.red)
                }
                LabeledContent("Old projects") {
                    Button("Tidy Up Projects…") { tidyingProjects = true }.disabled(view.projects.isEmpty).accessibilityIdentifier("tidyUpProjects")
                }
            } footer: { Text("Each immediate subfolder is a project. An empty folder works; agents create projects in it. Archived projects stay in the folder; ymux leaves them out of New goal and quick chat.").frame(maxWidth: .infinity, alignment: .leading) }
            RepositoryFoldersSettings(model: model)
            Section {
                LabeledContent("Goal manager's home") {
                    ProjectChoiceButton(model: model, selection: Binding(get: { view.state.settings.metaProject }, set: { model.state.settings.metaProject = $0 }), noneTitle: "None")
                }
            } footer: { Text("The project the goal manager works from. It can still reach every project.").frame(maxWidth: .infinity, alignment: .leading) }
            Section {
                FreshLeadThresholdPicker(selection: Binding(get: { view.state.settings.newBackgroundGoalThreshold }, set: { tokens in
                    do { try model.setBackgroundFreshLeadThreshold(tokens) }
                    catch { model.ui.errorMessage = error.localizedDescription }
                }))
            } header: { Text("Background goals") } footer: {
                Text("For new background goals, start a fresh lead when idle above this many context tokens. Existing goals keep their thresholds.")
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Toggle("Goal notifications", isOn: Binding(get: { view.state.settings.notifiesAgentPosts }, set: { model.state.settings.notifyAgentPosts = $0; model.saveUI() }))
                Toggle("Only notify me about requests and problems", isOn: Binding(get: { view.state.settings.notifiesOnlyRequests }, set: { model.state.settings.notifyOnlyRequests = $0; model.saveUI() }))
                    .disabled(!view.state.settings.notifiesAgentPosts)
            } header: { Text("Notifications") } footer: { Text("Not shown while you're reading that goal's discussion. Banners and sounds follow System Settings › Notifications › \(AppVersion.name).").frame(maxWidth: .infinity, alignment: .leading) }
            Section {
                GlobalHotkeySettings(model: model)
            } header: { Text("Global hotkey") } footer: { Text("Works from any app; press it again with ymux in front to hide ymux. Use ⌃, or ⌘ with ⌥. No extra macOS permission is needed.").frame(maxWidth: .infinity, alignment: .leading) }
            DictationSettings(model: model)
        }.formStyle(.grouped)
        .sheet(isPresented: $tidyingProjects) { TidyUpProjectsSheet(model: model) }
    }
    static func found(_ count: Int, archived: Int) -> String {
        "\(count) project\(count == 1 ? "" : "s")" + (archived > 0 ? ", \(archived) archived" : "")
    }
    private var advanced: some View {
        Form {
            Section("Tools") {
                ToolPathField(title: "Codex", path: Binding(get: { view.state.settings.executable }, set: { model.state.settings.executable = $0 }), model: model)
                ToolPathField(title: "Claude Code", path: Binding(get: { view.state.settings.claudeExecutable ?? model.claudeExecutable }, set: { model.state.settings.claudeExecutable = $0 }), model: model)
                ToolPathField(title: "Antigravity", path: Binding(get: { view.agyExecutable }, set: { model.state.settings.agyExecutable = $0 }), model: model)
                ToolPathField(title: "Pi", path: Binding(get: { view.state.settings.piExecutable ?? model.piExecutable }, set: { model.state.settings.piExecutable = $0 }), model: model)
            }
            CodexClientIdentitySettings(model: model)
            Section {
                Toggle("Hibernate idle agents", isOn: Binding(get: { view.state.settings.hibernatesIdleAgents }, set: { model.state.settings.hibernateIdleAgents = $0; model.saveUI() }))
                    .accessibilityIdentifier("hibernateIdleAgents")
            } header: { Text("Memory") } footer: { Text("Ends the process of a Claude Code or Antigravity agent that has been idle for 15 minutes while its goal waits for a check or for you, or runs in the background. It resumes with its conversation when there's work, when you reply, or when you choose Resume.").multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading) }
            Section {
                Button("Restart Codex with the installed version") { model.ui.perform { try await model.restartHost() } }.disabled(!view.host.codexConnected)
            } footer: { Text("Agents must be idle and terminals detached. Only ymux's own Codex service restarts.").frame(maxWidth: .infinity, alignment: .leading) }
        }.formStyle(.grouped)
    }
}

private struct CodexClientIdentitySettings: View {
    private enum Choice: Hashable { case codexDefault, ymux, custom }

    let model: Coordinator
    @State private var choosingCustom = false
    @State private var needsRestart = false
    @State private var draft = ""

    private var identity: CodexClientIdentity { model.view.state.settings.codexClientIdentity ?? .codexDefault }
    private var choice: Choice {
        if choosingCustom { return .custom }
        switch identity {
        case .codexDefault: return .codexDefault
        case .ymux: return .ymux
        case .custom: return .custom
        }
    }
    private var customName: String? { CodexClientIdentity.validCustomName(draft) }

    var body: some View {
        Section {
            Picker("Client identity", selection: Binding(get: { choice }, set: select)) {
                Text("Codex default").tag(Choice.codexDefault)
                Text("ymux").tag(Choice.ymux)
                Text("Custom").tag(Choice.custom)
            }.accessibilityIdentifier("codexClientIdentity")
            if choice == .custom {
                HStack {
                    TextField("Custom name", text: $draft)
                        .accessibilityIdentifier("codexCustomClientName")
                        .onSubmit(saveCustomName)
                    Button("Save", action: saveCustomName)
                        .disabled(customName.map { identity == .custom($0) } ?? true)
                }
                if !draft.isEmpty && customName == nil {
                    Text("Use 1–64 letters (A–Z), digits, dots, underscores or hyphens. Codex’s internal names are reserved.")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Codex")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Restart Codex below to apply this identity on this Mac. It applies only to new threads. Resumed threads keep their saved originator.")
                if needsRestart {
                    Text("The running Codex service reports a different identity.").foregroundStyle(Color.orange)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            if case .custom(let name) = identity { draft = name }
        }
        // The running service can report a different identity on thread/start.
        // That flag lives outside WorkspaceView. Read it after each change,
        // and update the warning only when the result changes.
        .onReceive(model.objectWillChange.receive(on: RunLoop.main)
            .map { model.codexClientIdentityNeedsRestart }
            .prepend(model.codexClientIdentityNeedsRestart)
            .removeDuplicates()) { needsRestart = $0 }
    }

    private func select(_ choice: Choice) {
        choosingCustom = choice == .custom
        switch choice {
        case .codexDefault: save(.codexDefault)
        case .ymux: save(.ymux)
        case .custom: break
        }
    }

    private func saveCustomName() {
        guard let customName else { return }
        draft = customName
        save(.custom(customName))
    }

    private func save(_ identity: CodexClientIdentity) {
        model.state.settings.codexClientIdentity = identity
        model.saveUI()
    }
}

private struct RepositoryFoldersSettings: View {
    let model: Coordinator
    private var folders: [String] { model.view.state.settings.repositoryFolders ?? [] }

    var body: some View {
        Section {
            ForEach(folders, id: \.self) { path in
                HStack {
                    Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                    Spacer()
                    Button {
                        save(folders.filter { $0 != path })
                    } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).accessibilityLabel("Remove \(path)").help("Remove folder")
                }
            }
            Button("Add Folders…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = true
                panel.begin { result in
                    guard result == .OK else { return }
                    let additions = panel.urls.map(\.path).filter { !folders.contains($0) }
                    save(folders + additions)
                }
            }
        } header: { Text("Repository folders") } footer: {
            Text("ymux looks here for Git clones when a goal moves to this Mac. Leave the list empty to use $GIT_ROOT and the standard folders under your home folder.")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func save(_ paths: [String]) {
        model.state.settings.repositoryFolders = paths
        model.saveUI()
    }
}

/// Settings › General › Dictation (#428): a dictation app's paste goes to the reply box's target.
struct DictationSettings: View {
    let model: Coordinator
    @State private var typed = ""
    private var apps: [String] { model.view.state.settings.dictationAppIDs }

    var body: some View {
        Section {
            Toggle("Send dictated text", isOn: Binding(get: { model.view.state.settings.sendsDictatedText }, set: { model.state.settings.sendDictatedText = $0; model.saveUI() }))
                .accessibilityIdentifier("sendDictatedText")
            ForEach(apps, id: \.self) { id in
                HStack {
                    DictationAppLabel(bundleID: id)
                    Spacer()
                    Button { save(apps.filter { $0 != id }) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).accessibilityLabel("Remove \(id)").help("Remove app")
                }
            }
            HStack {
                TextField("Bundle ID", text: $typed, prompt: Text("Bundle ID, such as com.pais.handy"))
                    .labelsHidden().onSubmit(addTyped).accessibilityIdentifier("dictationBundleID")
                Button("Add", action: addTyped).disabled(DictationPaste.cleaned(typed) == nil)
                Button("Choose App…", action: chooseApp)
            }
        } header: { Text("Dictation") } footer: {
            Text("When one of these apps pastes what you said, ymux sends it to the current reply target. If you're already typing in the reply box, it sends the transcription together with your draft. In another text box, such as a Review comment, New goal or a terminal, it's only pasted. Turn off Send dictated text to leave the text in the reply box. Works with apps that paste with ⌘V, such as Handy.")
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func addTyped() {
        guard DictationPaste.cleaned(typed) != nil else { return }
        save(DictationPaste.adding(typed, to: apps)); typed = ""
    }
    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.begin { result in
            guard result == .OK else { return }
            let ids = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
            save(ids.reduce(apps) { DictationPaste.adding($1, to: $0) })
        }
    }
    private func save(_ ids: [String]) {
        model.state.settings.dictationApps = ids
        model.saveUI()
    }
}

/// An installed app's icon and name, with its bundle ID; just the ID when it isn't installed.
private struct DictationAppLabel: View {
    let bundleID: String
    var body: some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        HStack(spacing: 8) {
            if let url { Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 20, height: 20) }
            else { Image(systemName: "app.dashed").frame(width: 20, height: 20).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 1) {
                if let url { Text(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")) }
                Text(bundleID).font(url == nil ? .body : .caption).foregroundStyle(url == nil ? .primary : .secondary).textSelection(.enabled)
            }
        }.help(url?.path ?? "Not installed on this Mac")
    }
}

/// Whitespace around a path goes when you leave the field, and when a saved one comes up.
/// It stays while you type, because a path can contain spaces (#240).
private struct ToolPathField: View {
    let title: String
    @Binding var path: String
    let model: Coordinator
    @FocusState private var focused: Bool
    var body: some View {
        TextField(title, text: $path)
            .focused($focused)
            .onSubmit(trim)
            .onAppear(perform: trim)
            .onChange(of: focused) { _, focused in if !focused { trim() } }
    }
    private func trim() {
        let trimmed = YmuxCore.Settings.toolPath(path)
        guard trimmed != path else { return }
        path = trimmed; model.saveUI()
    }
}

/// `pane` is a tab that an optional part of the app adds, by its `SettingsPane.id`.
enum SettingsTab: Hashable { case general, models, appearance, pane(String), remoteHosts, advanced }
/// A Settings tab from a part of the app that a build can leave out (`AppExtensions`, #310):
/// Phone, in builds with phone access. It sits after Appearance.
package struct SettingsPane: Identifiable {
    package let id: String
    let title: String, systemImage: String
    let content: () -> AnyView
    package init(id: String, title: String, systemImage: String, content: @escaping () -> AnyView) {
        self.id = id; self.title = title; self.systemImage = systemImage; self.content = content
    }
}
@MainActor final class SettingsSelection: ObservableObject {
    @Published var tab = SettingsTab.general
    @Published var modelProvider = AgentProvider.codex
    @Published var refreshingModels = false
}

/// Hosts Settings in its own window, as Mac apps do.
@MainActor final class NextSettingsWindow: NSObject, NSWindowDelegate {
    static let shared = NextSettingsWindow()
    /// Tabs from optional parts of the app (`AppExtensions`); set at launch.
    var panes: [SettingsPane] = []
    private var window: NSWindow?
    private let selection = SettingsSelection()
    /// Shows Settings, on `tab` when given (the Remote hosts popover opens Remote hosts, #290).
    func show(model: Coordinator, tab: SettingsTab? = nil, presentation: WindowPresentation = .automatic) {
        if let tab { selection.tab = tab }
        if window == nil {
            let w = AuxiliaryWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 680), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "Settings"; w.isReleasedWhenClosed = false; w.delegate = self
            w.contentView = nil
            w.contentMinSize = NSSize(width: 640, height: 520)
            w.center(); window = w
        }
        if let window, window.contentView == nil {
            let content = NSHostingView(rootView: NextSettingsView(model: model, selection: selection))
            // A tab's ideal size must not resize the window when switching tabs.
            content.sizingOptions = [.minSize]
            window.contentView = content
        }
        presentation.show(window)
    }
    func windowWillClose(_ notification: Notification) {
        // Keep the frame and selection, but drop every SwiftUI observer. A retained,
        // closed NSWindow otherwise keeps redrawing Models on each state change (#341).
        window?.contentView = nil
    }
}
