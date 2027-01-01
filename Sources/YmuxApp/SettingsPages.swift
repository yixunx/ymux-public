import SwiftUI
import AppKit
import YmuxCore

/// The explanation under a group of settings.
struct SettingsNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Settings → General: where projects and clones are, and how goals start.
struct GeneralSettings: View {
    let model: Coordinator
    @State private var tidyingProjects = false
    private var view: WorkspaceView { model.view }
    var body: some View {
        Form {
            Section {
                LabeledContent("Projects folder") {
                    HStack {
                        Text(view.state.settings.projectRoot).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary).textSelection(.enabled)
                        Button("Choose…") { chooseProjectRoot(model) }
                    }
                }
                LabeledContent("Found") {
                    Text(view.discoveringProjects ? "Looking…" : view.projectDiscoveryError ?? NextSettingsView.found(view.projects.count, archived: view.archivedCatalogProjects.count)).foregroundStyle(view.projectDiscoveryError == nil ? .secondary : Color.red)
                }
                LabeledContent("Old projects") {
                    Button("Tidy Up Projects…") { tidyingProjects = true }.disabled(view.projects.isEmpty).accessibilityIdentifier("tidyUpProjects")
                }
            } header: { Text("Projects").id("projects") } footer: {
                SettingsNote("Each immediate subfolder is a project. An empty folder works; agents create projects in it. Archived projects stay in the folder; ymux leaves them out of New goal and quick chat.")
            }
            RepositoryFoldersSettings(model: model)
            Section {
                LabeledContent("Goal manager's home") {
                    ProjectChoiceButton(model: model, selection: Binding(get: { view.state.settings.metaProject }, set: { model.state.settings.metaProject = $0 }), noneTitle: "None")
                }
            } header: { Text("Goal manager").id("managerHome") } footer: { SettingsNote("The project the goal manager works from. It can still reach every project.") }
            Section {
                FreshLeadThresholdPicker(selection: Binding(get: { view.state.settings.newBackgroundGoalThreshold }, set: { tokens in
                    do { try model.setBackgroundFreshLeadThreshold(tokens) }
                    catch { model.ui.errorMessage = error.localizedDescription }
                }))
            } header: { Text("Background goals").id("backgroundGoals") } footer: {
                SettingsNote("For new background goals, start a fresh lead when idle above this many context tokens. Existing goals keep their thresholds.")
            }
        }.formStyle(.grouped)
        .sheet(isPresented: $tidyingProjects) { TidyUpProjectsSheet(model: model) }
    }
}

struct AppearanceSettings: View {
    let model: Coordinator
    private var paneHighlight = PaneHighlight()
    var body: some View {
        Form {
            AppIconSettings(model: model)
            Section {
                Picker("Keyboard focus", selection: Binding(get: { paneHighlight.mode }, set: { paneHighlight.mode = $0 })) {
                    Text("Subtle header tint").tag(PaneHighlight.Mode.headerTint)
                    Text("Outline").tag(PaneHighlight.Mode.outline)
                    Text("Off").tag(PaneHighlight.Mode.off)
                }
            } header: { Text("Focused pane").id("focus") } footer: {
                SettingsNote("Show where keyboard input goes in the sidebar, main page or agent panel.")
            }
            ThemeSettings(model: model)
            FontSizeSettings(model: model)
            DiscussionWidthSettings(model: model)
        }.formStyle(.grouped)
    }
}

struct NotificationSettings: View {
    let model: Coordinator
    private var settings: YmuxCore.Settings { model.view.state.settings }
    var body: some View {
        Form {
            Section {
                Toggle("Goal notifications", isOn: Binding(get: { settings.notifiesAgentPosts }, set: { model.state.settings.notifyAgentPosts = $0; model.saveUI() }))
                Toggle("Only notify me about requests and problems", isOn: Binding(get: { settings.notifiesOnlyRequests }, set: { model.state.settings.notifyOnlyRequests = $0; model.saveUI() }))
                    .disabled(!settings.notifiesAgentPosts)
            } footer: { SettingsNote("Not shown while you're reading that goal's discussion.") }
            Section {
                LabeledContent("Banners and sounds") {
                    Button("Open System Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                    }
                }
            } footer: { SettingsNote("They follow System Settings → Notifications → \(AppVersion.name).") }
        }.formStyle(.grouped)
    }
}

/// Settings → Dictation (#428): a dictation app's paste goes to the reply box's target.
struct DictationSettings: View {
    let model: Coordinator
    @State private var typed = ""
    private var apps: [String] { model.view.state.settings.dictationAppIDs }

    var body: some View {
        Form {
            Section {
                Toggle("Send dictated text", isOn: Binding(get: { model.view.state.settings.sendsDictatedText }, set: { model.state.settings.sendDictatedText = $0; model.saveUI() }))
                    .accessibilityIdentifier("sendDictatedText")
            } footer: {
                SettingsNote("When an app below pastes what you said, ymux sends it to the current reply target. If you're already typing in the reply box, it sends the transcription together with your draft. In another text box, such as a Review comment, New goal or a terminal, it's only pasted. Turn this off to leave the text in the reply box.")
            }
            Section {
                if apps.isEmpty { Text("No dictation apps").foregroundStyle(.secondary) }
                ForEach(apps, id: \.self) { id in
                    HStack {
                        DictationAppLabel(bundleID: id)
                        Spacer()
                        Button { save(apps.filter { $0 != id }) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("Remove \(id)").help("Remove app")
                    }
                }
                LabeledContent("Add an installed app") { Button("Choose App…", action: chooseApp) }
                LabeledContent("Add by bundle ID") {
                    HStack {
                        TextField("Bundle ID", text: $typed, prompt: Text("com.example.app"))
                            .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.leading).frame(minWidth: 150, maxWidth: 240)
                            .onSubmit(addTyped).accessibilityIdentifier("dictationBundleID")
                        Button("Add", action: addTyped).disabled(DictationPaste.cleaned(typed) == nil)
                    }
                }
            } header: { Text("Dictation apps").id("dictationApps") } footer: { SettingsNote("Works with apps that paste with ⌘V, such as Handy (com.pais.handy).") }
        }.formStyle(.grouped)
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

struct AdvancedSettings: View {
    let model: Coordinator
    private var view: WorkspaceView { model.view }
    var body: some View {
        Form {
            Section {
                ToolPathField(title: "Codex", path: Binding(get: { view.state.settings.executable }, set: { model.state.settings.executable = $0 }), model: model)
                ToolPathField(title: "Claude Code", path: Binding(get: { view.state.settings.claudeExecutable ?? model.claudeExecutable }, set: { model.state.settings.claudeExecutable = $0 }), model: model)
                ToolPathField(title: "Antigravity", path: Binding(get: { view.agyExecutable }, set: { model.state.settings.agyExecutable = $0 }), model: model)
                ToolPathField(title: "Pi", path: Binding(get: { view.state.settings.piExecutable ?? model.piExecutable }, set: { model.state.settings.piExecutable = $0 }), model: model)
            } header: { Text("Command-line tools").id("tools") } footer: { SettingsNote("The program ymux runs for each provider's agents.") }
            CodexClientIdentitySettings(model: model)
            Section {
                LabeledContent("Codex service") {
                    Button("Restart Codex with the installed version") { model.ui.perform { try await model.restartHost() } }.disabled(!view.host.codexConnected)
                }.id("restartCodex")
            } footer: { SettingsNote("Agents must be idle and terminals detached. Only ymux's own Codex service restarts.") }
            Section {
                Toggle("Hibernate idle agents", isOn: Binding(get: { view.state.settings.hibernatesIdleAgents }, set: { model.state.settings.hibernateIdleAgents = $0; model.saveUI() }))
                    .accessibilityIdentifier("hibernateIdleAgents")
            } header: { Text("Memory").id("memory") } footer: {
                SettingsNote("Ends the process of a Claude Code or Antigravity agent that has been idle for 15 minutes while its goal waits for a check or for you, or runs in the background. It resumes with its conversation when there's work, when you reply, or when you choose Resume.")
            }
            AgyApprovalRulesSettings(model: model)
        }.formStyle(.grouped)
    }
}

/// Antigravity ACP auto-approval toggle and persistent approval rules saved in ymux and mirrored
/// to `~/.gemini/antigravity-cli/settings.json`.
private struct AgyApprovalRulesSettings: View {
    let model: Coordinator
    @State private var newPattern = ""
    @State private var errorMessage: String?

    private var rules: [AgyApprovalRule] { model.view.state.settings.agyApprovalRules ?? [] }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Auto-approve Antigravity tool calls", isOn: Binding(
                    get: { model.view.state.settings.autoApprovesAgy },
                    set: { enabled in
                        do { try model.setAgyAutoApprove(enabled); errorMessage = nil }
                        catch { errorMessage = error.localizedDescription }
                    }
                ))
                .accessibilityIdentifier("agyAutoApprove")
                Text("Automatically approves ACP tool calls (including unsandboxed commands) in non-read-only Antigravity sessions. Read-only sessions and explicit permissions.deny rules in ~/.gemini/antigravity-cli/settings.json are still enforced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if rules.isEmpty {
                Text("No saved approval rules yet. Use “Allow similar → Forever” on any Antigravity approval card, or add one below.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(rules) { rule in
                    HStack(spacing: 8) {
                        Text(rule.pattern)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        if rule.syncedToSettings {
                            Text("Synced")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                                .help("Mirrored in ~/.gemini/antigravity-cli/settings.json")
                        }
                        Button(role: .destructive) {
                            do { try model.removeAgyApprovalRule(id: rule.id); errorMessage = nil }
                            catch { errorMessage = error.localizedDescription }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove rule from ymux and Antigravity settings.json")
                        .accessibilityLabel("Remove \(rule.pattern)")
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("Approval rule", text: $newPattern, prompt: Text("command(git status) or mcp(server/*)"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .onSubmit(addRule)
                    .accessibilityIdentifier("agy-approval-rule-input")
                Button("Add Rule", action: addRule)
                    .disabled(!AgyApprovalRule.isValid(newPattern))
            }

            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Antigravity approvals").id("agyApprovalRules")
        } footer: {
            SettingsNote("When auto-approve is off, saved rules apply immediately to running Antigravity sessions and mirror verified syntax to ~/.gemini/antigravity-cli/settings.json.")
        }
    }

    private func addRule() {
        let trimmed = newPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            _ = try model.addAgyApprovalRule(pattern: trimmed)
            newPattern = ""
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// A tool's path, whether a program is there, and a panel to choose it.
///
/// Whitespace around a path goes when you leave the field, and when a saved one comes up.
/// It stays while you type, because a path can contain spaces (#240).
private struct ToolPathField: View {
    let title: String
    @Binding var path: String
    let model: Coordinator
    @FocusState private var focused: Bool
    @State private var status = ToolPathStatus.missing
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).frame(width: 90, alignment: .leading).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    TextField(title, text: $path)
                        .labelsHidden().textFieldStyle(.roundedBorder).font(.callout.monospaced()).multilineTextAlignment(.leading)
                        .focused($focused)
                        .onSubmit(trim)
                        .accessibilityIdentifier("toolPath-" + title)
                    Button("Choose…", action: choose).accessibilityLabel("Choose \(title)")
                }
                HStack(spacing: 4) { Image(systemName: status.symbol); Text(status.text) }
                    .font(.caption).foregroundStyle(status == .found ? Color.secondary : Color.orange)
                    .accessibilityIdentifier("toolStatus-" + title)
            }
        }
        .onAppear { trim(); check() }
        // Leaving the page takes the field away without a focus change.
        .onDisappear(perform: trim)
        .onChange(of: focused) { _, focused in if !focused { trim(); check() } }
        .onChange(of: path) { check() }
        // Installing the tool in a terminal fixes the status on return.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in check() }
    }
    private func check() { status = ToolPathStatus(path) }
    private func trim() {
        let trimmed = YmuxCore.Settings.toolPath(path)
        guard trimmed != path else { return }
        path = trimmed; model.saveUI()
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        // Tools are usually in hidden folders and are often links, whose own path survives updates.
        panel.showsHiddenFiles = true; panel.resolvesAliases = false
        panel.message = "Choose the \(title) program"
        panel.directoryURL = URL(fileURLWithPath: YmuxCore.Settings.toolPath(path)).deletingLastPathComponent()
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            path = url.path; model.saveUI()
        }
    }
}

/// Whether a tool's path can run.
enum ToolPathStatus: Equatable {
    case found, notExecutable, missing
    init(_ path: String) {
        let path = YmuxCore.Settings.toolPath(path)
        var folder: ObjCBool = false
        if !FileManager.default.fileExists(atPath: path, isDirectory: &folder) { self = .missing }
        else { self = !folder.boolValue && FileManager.default.isExecutableFile(atPath: path) ? .found : .notExecutable }
    }
    var text: String {
        switch self {
        case .found: "Found"
        case .notExecutable: "Not a program that can run"
        case .missing: "Nothing is installed here"
        }
    }
    var symbol: String { self == .found ? "checkmark.circle.fill" : "exclamationmark.triangle.fill" }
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
            Text("Codex").id("codexIdentity")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                SettingsNote("Restart Codex below to apply this identity on this Mac. It applies only to new threads. Resumed threads keep their saved originator.")
                if needsRestart {
                    Label("The running Codex service reports a different identity.", systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Color.orange)
                }
            }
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
            if folders.isEmpty { Text("No folders added").foregroundStyle(.secondary) }
            ForEach(folders, id: \.self) { path in
                HStack(spacing: 8) {
                    Image(systemName: "folder").foregroundStyle(.secondary).accessibilityHidden(true)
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
        } header: { Text("Repository folders").id("repositories") } footer: {
            SettingsNote("ymux looks here for Git clones when moving goals. New and resumed Antigravity sessions add these folders to the workspace and shell sandbox (--add-dir and trustedWorkspaces). This expands access without limiting agents to these folders. If empty, Antigravity adds only $GIT_ROOT when set. Goal moves also search standard home folders.")
        }
    }

    private func save(_ paths: [String]) {
        model.state.settings.repositoryFolders = paths
        model.saveUI()
    }
}
