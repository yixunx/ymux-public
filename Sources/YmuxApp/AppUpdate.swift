import SwiftUI
import AppKit
import YmuxCore
import YmuxMac

/// Notices when an install replaces this app's bundle while it runs. The process keeps
/// running the old build from `replaced-bundles` until the user restarts.
@MainActor final class AppUpdateMonitor: ObservableObject {
    /// The installed app's name and version, once the bundle this process launched from was replaced.
    @Published private(set) var installedVersion: String?
    /// Quits and starts the installed version (#289), set by the app delegate.
    var restart: (() -> Void)?
    private let launchPath = ReplacedBundles.executablePath(getpid())
    private var timer: Timer?

    func start() {
        // Unpackaged `swift run` builds are replaced by every rebuild; only installed apps report.
        guard AppVersion.channel != "unpackaged", launchPath != nil else { return }
        let root = AppData.channelDirectory.appendingPathComponent(ReplacedBundles.directoryName)
        Task.detached(priority: .utility) { ReplacedBundles.prune(root) }
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.check() } }
    }

    func check() {
        guard installedVersion == nil, ReplacedBundles.executablePath(getpid()) != launchPath else { return }
        let info = NSDictionary(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist"))
        let version = (info?["CFBundleShortVersionString"] as? String).map { v in (info?["CFBundleVersion"] as? String).map { "\(v) (build \($0))" } ?? v }
        installedVersion = "\(info?["CFBundleName"] as? String ?? AppVersion.name) \(version ?? "(new version)")"
        timer?.invalidate(); timer = nil
    }
}

/// Shown across the bottom of the workspace once a newer build is installed.
struct AppUpdateBanner: View {
    @ObservedObject var monitor: AppUpdateMonitor
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        if let version = monitor.installedVersion {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(theme.attentionColor)
                Text("\(version) is installed. Restart ymux to use it.")
                    .font(.callout).lineLimit(2)
                Spacer(minLength: 0)
                if let restart = monitor.restart { Button("Restart ymux") { restart() }.controlSize(.small) }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(theme.attentionColor.opacity(0.15))
            .overlay(alignment: .top) { Divider() }
        }
    }
}

/// Shown across the bottom of the workspace until ymux can read a projects folder.
struct ProjectsFolderBanner: View {
    /// Read through its view, so the banner redraws only when these change (`ViewTracking`).
    let model: Coordinator
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        if !model.view.discoveringProjects, let problem = model.view.projectDiscoveryError {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.questionmark").foregroundStyle(theme.attentionColor)
                Text(problem).font(.callout).lineLimit(2)
                Spacer(minLength: 0)
                Button("Choose Folder…") { chooseProjectRoot(model) }.controlSize(.small)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(theme.attentionColor.opacity(0.15))
            .overlay(alignment: .top) { Divider() }
        }
    }
}
