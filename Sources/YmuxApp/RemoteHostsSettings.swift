import SwiftUI
import AppKit
import YmuxCore
import YmuxMac

/// Settings → Remote Hosts (step 6b): servers whose `ymuxd` goals this Mac shows beside its
/// own. Each has a name and a connect command; the command's stdin and stdout speak the
/// host API (docs/ymuxd.md). Saved in this Mac's settings.
struct RemoteHostsSettings: View {
    let selection: SettingsSelection
    @ObservedObject private var remotes = RemoteHosts.shared
    @State private var editing: RemoteHostConfig?
    @State private var error: String?
    var body: some View {
        Form {
            Section {
                if remotes.hosts.isEmpty {
                    Text("No remote hosts. Add one to see a server's goals under your own in the sidebar.").foregroundStyle(.secondary)
                }
                ForEach(remotes.hosts, id: \.config.id) { host in
                    RemoteHostRow(host: host, work: selection.work(on: host.config.id), edit: { editing = host.config }, remove: { save(remotes.configs.filter { $0.id != host.config.id }) })
                }
                Button("Add Remote Host…") { editing = RemoteHostConfig(name: "", command: RemoteHostConfig.commandTemplate) }
                if let error { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout) }
            } footer: {
                SettingsNote("The connect command runs in a login shell; its stdin and stdout speak the host API. For a Coder workspace: \(RemoteHostConfig.commandTemplate)")
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { config in
            RemoteHostEditor(config: config) { saved in
                var configs = remotes.configs
                if let i = configs.firstIndex(where: { $0.id == saved.id }) { configs[i] = saved } else { configs.append(saved) }
                save(configs); editing = nil
            } cancel: { editing = nil }
        }
    }
    private func save(_ configs: [RemoteHostConfig]) {
        do { try remotes.save(configs); error = nil } catch { self.error = error.localizedDescription }
    }
}

private struct RemoteHostEditor: View {
    @State var config: RemoteHostConfig
    let done: (RemoteHostConfig) -> Void
    let cancel: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(config.name.isEmpty ? "Add a Remote Host" : "Edit \(config.name)").font(.headline)
            TextField("Name", text: $config.name, prompt: Text("Work Coder"))
            TextField("Connect command", text: $config.command, axis: .vertical).font(.body.monospaced()).lineLimit(2...4)
            if let warning = RemoteHostConfig.localTildeWarning(config.command) { Text(warning).font(.caption).foregroundStyle(.orange) }
            Text("Replace <workspace> with the workspace's name. Any command whose stdin and stdout speak the host API works, such as ssh box '~/.local/bin/ymuxd' connect.")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 5) {
                Text("VS Code remote").font(.callout)
                TextField("VS Code remote", text: Binding(get: { config.vsCodeRemote ?? "" }, set: {
                    config.vsCodeRemote = $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
                }), prompt: Text("Automatic")).font(.body.monospaced())
                if let url = VSCodeRemoteLocation(host: config)?.url(for: "/path/to/checkout", directory: true) {
                    Text((config.vsCodeRemote == nil ? "Automatic preview: " : "Override preview: ") + url.absoluteString)
                        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    Text("Enter an SSH host or a vscode:// URL template with {path} to open this host in VS Code.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Save") { done(config) }.keyboardShortcut(.defaultAction)
                    .disabled(config.name.trimmingCharacters(in: .whitespaces).isEmpty || config.command.contains("<workspace>") || config.command.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }.padding(20).frame(width: 520)
    }
}

/// One host: its link, its ymuxd's version, and installing or updating ymuxd there.
private struct RemoteHostRow: View {
    @ObservedObject private var status: RemoteStatus
    let host: RemoteHost
    let edit: () -> Void
    let remove: () -> Void
    @ObservedObject private var work: RemoteHostWork
    @ObservedObject private var install: YmuxdInstall
    @State private var confirmingUpdate = false
    init(host: RemoteHost, work: RemoteHostWork, edit: @escaping () -> Void, remove: @escaping () -> Void) {
        self.host = host; self.edit = edit; self.remove = remove; _status = ObservedObject(wrappedValue: host.status)
        _work = ObservedObject(wrappedValue: work); _install = ObservedObject(wrappedValue: work.install)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                RemoteLinkLine(host: host)
                Spacer()
                Button("Edit…", action: edit)
                Button("Remove", role: .destructive, action: remove)
            }
            Text(host.config.command).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            if let skew = YmuxdInstall.skew(host) { Label(skew, systemImage: "arrow.triangle.2.circlepath").font(.callout).foregroundStyle(.orange) }
            else if let hello = host.hello { Text("ymuxd \(hello.ymuxVersion) on \(hello.hostName)").font(.callout).foregroundStyle(.secondary) }
            if let reason = host.offlineReason { Text(reason).font(.callout).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled) }
            // Goals whose local tasks start here without asking (#362).
            if let runner = RemoteHosts.shared.localTasks { TrustedLocalTaskGoalsList(runner: runner, host: host) }
            HStack {
                Button(work.refreshingModels ? "Loading…" : "Refresh models") {
                    work.refreshingModels = true; work.modelResult = nil
                    Task { work.modelResult = await host.refreshModels(); work.refreshingModels = false }
                }
                    .accessibilityIdentifier("refresh-models-" + host.config.id)
                    .disabled(work.refreshingModels || install.running)
                    .help("Reloads this host's model catalog from its agent CLIs")
                Button(install.running ? "Installing…" : (YmuxdInstall.skew(host) != nil ? "Update ymuxd" : "Install or Update ymuxd")) {
                    if host.view.state.sessions.contains(where: { !$0.isHistoryOnly && host.view.agentIsRunning($0) }) { confirmingUpdate = true }
                    else { install.start(host) }
                }
                    .accessibilityIdentifier("ymuxd-update-" + host.config.id)
                    .disabled(install.running || YmuxdInstaller.runner(forConnectCommand: host.config.command) == nil)
                    .help(YmuxdInstaller.runner(forConnectCommand: host.config.command) == nil ? "The connect command must end with ymuxd connect" : "Copies this app's ymuxd \(AppVersion.version) to ~/.local/bin/ymuxd on the host and runs its agent update hook if present")
            }
            if let result = work.modelResult {
                Text(result.message).font(.callout).foregroundStyle(result.outcome == .failed ? Color.red : Color.secondary).textSelection(.enabled)
            }
            if !install.log.isEmpty {
                ScrollView { Text(install.log).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 220)
            }
            if install.done {
                VStack(alignment: .leading, spacing: 4) {
                    Text(YmuxdInstaller.startupHook).font(.caption).textSelection(.enabled)
                    Button("Copy Startup Line") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(YmuxdInstall.hookLine, forType: .string)
                    }.font(.caption)
                }
            }
        }.padding(.vertical, 4)
        .alert("Update while agents are running?", isPresented: $confirmingUpdate) {
            Button("Cancel", role: .cancel) {}
            Button("Update") { install.start(host) }
        } message: {
            Text("The agent update hook can replace files used by running turns on \(host.config.name). A ymuxd version change also restarts it and ends those turns.")
        }
    }
}

/// What Settings is doing on one host. `SettingsSelection` keeps it while other pages show.
@MainActor final class RemoteHostWork: ObservableObject {
    let install = YmuxdInstall()
    @Published var refreshingModels = false
    @Published var modelResult: HostModelRefreshResult?
    var busy: Bool { refreshingModels || install.running }
}

/// Installs or updates ymuxd on one host with `YmuxdInstaller`, over the connect
/// command's SSH. The binary is the release asset for this app's version, downloaded
/// with `gh` (the repository is private), or the file `YMUX_YMUXD_BINARY` names (a build
/// that isn't released yet).
@MainActor final class YmuxdInstall: ObservableObject {
    @Published var running = false
    @Published var log = ""
    @Published var done = false
    static var hookLine: String { YmuxdInstaller.startupHook.split(separator: "\n").map(String.init).first { $0.contains("ensure-running") }?.trimmingCharacters(in: .whitespaces) ?? "" }

    /// The version skew `hello` shows, as an offer to update.
    static func skew(_ host: RemoteHost) -> String? {
        guard let hello = host.hello, AppVersion.version != "development", hello.ymuxVersion != AppVersion.version else { return nil }
        return "ymuxd \(hello.ymuxVersion) on \(hello.hostName); this app is \(AppVersion.version)"
    }

    func start(_ host: RemoteHost) {
        running = true; done = false; log = ""
        let command = host.config.command, version = AppVersion.version
        let local = ProcessInfo.processInfo.environment["YMUX_YMUXD_BINARY"].map { URL(fileURLWithPath: $0) }
        Task {
            do {
                var installer = YmuxdInstaller(download: Self.ghDownload)
                installer.shell = "/bin/zsh"
                let result = try await installer.install(connectCommand: command, version: version, source: local.map { .file($0, sha256: nil) } ?? .release) { line in
                    Task { @MainActor in self.log += (self.log.isEmpty ? "" : "\n") + line }
                }
                log += (log.isEmpty ? "" : "\n") + result.summary
                done = true
                host.reconnectNow()
                log += "\nRefreshing the host's model capabilities"
                do { try await host.refreshModelCapabilitiesAfterUpdate(); log += "\nRefreshed the host's model capabilities." }
                catch { log += "\nModel refresh failed: " + error.localizedDescription }
            } catch { log += (log.isEmpty ? "" : "\n") + "Failed: " + error.localizedDescription }
            running = false
            #if DEBUG || YMUX_PROBE
            if host.config.id == "issue-346-fixture", let out = CaptureHarness.out,
               ProcessInfo.processInfo.environment["YMUX_CAPTURE_AGENT_UPDATE"] == "1" {
                try? log.write(to: out.appendingPathComponent("dev-install.log"), atomically: true, encoding: .utf8)
                await CaptureHarness.wait()
                try? host.view.availableModelChoices.map(\.id).joined(separator: "\n").write(to: out.appendingPathComponent("dev-models.log"), atomically: true, encoding: .utf8)
                await CaptureHarness.shot("agent-update-log", window: "Settings")
            }
            #endif
        }
    }

    /// A release asset through `gh release download` (the user's own GitHub login).
    static let ghDownload: YmuxdInstaller.Download = { url in
        // …/releases/download/<tag>/<name>
        let parts = url.pathComponents
        guard parts.count >= 2, let i = parts.firstIndex(of: "download"), parts.indices.contains(i + 2) else { throw YmuxError.message("Not a release asset: \(url)") }
        let tag = parts[i + 1], name = parts[i + 2], repo = parts[1] + "/" + parts[2]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ymuxd-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = "gh release download \(CodexHost.quote(tag)) -R \(CodexHost.quote(repo)) -p \(CodexHost.quote(name)) -D \(CodexHost.quote(folder.path))"
        let output = try await YmuxdInstaller.runProcess(["/bin/zsh", "-lc", script], nil)
        guard output.status == 0 else { throw YmuxError.message("gh couldn't download \(name) of \(tag): " + output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try Data(contentsOf: folder.appendingPathComponent(name))
    }
}
