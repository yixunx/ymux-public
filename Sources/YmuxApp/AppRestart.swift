import AppKit
import YmuxCore
import YmuxMac

/// Restarting ymux with one command (#289): from the phone (`host.restart`) or the update
/// banner's Restart. It goes through the app's normal quit (`applicationShouldTerminate`):
/// agents' turns are interrupted as "Interrupt and quit" does, state is saved and Codex's
/// host stopped. At the end of the quit it starts `AppRelauncher`, which waits for this
/// process to exit and opens the bundle at the app's installed path, so a newly installed
/// version is what starts. A restart from the phone never shows the Mac's quit questions:
/// the phone asked them already.
@MainActor final class AppRestart: HostRestarter {
    /// Who asked for the restart in progress: "mac", or the phone's identity.
    private(set) var requestedBy: String?
    /// Whether the quit in progress is a restart from somewhere other than this Mac, which
    /// then skips the Mac's questions.
    var isRemote: Bool { requestedBy.map { $0 != Self.mac } ?? false }
    static let mac = "mac"
    /// Set by the app delegate: whether it's already quitting.
    var quitting: () -> Bool = { false }
    /// The agents a restart would interrupt now, for the log.
    var interruptedAgents: () -> Int = { 0 }
    let bundle = Bundle.main.bundleURL
    var log: URL { AppData.directory.appendingPathComponent(RestartLog.fileName) }

    var versions: (running: String, installed: String?) {
        let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        return InstalledVersion.describe(running: (AppVersion.version, AppVersion.build, AppVersion.commit),
                             installed: (info?["CFBundleShortVersionString"] as? String).map { ($0, info?["CFBundleVersion"] as? String ?? "unknown", info?["YmuxCommit"] as? String ?? "unknown") })
    }
    static func version(_ short: String, _ build: String) -> String { InstalledVersion.version(short, build) }

    var blocker: String? {
        if requestedBy != nil { return "ymux is already restarting" }
        if quitting() { return "ymux is already quitting" }
        // `swift run` builds have no bundle to open again.
        guard AppVersion.channel != "unpackaged", bundle.pathExtension == "app" else { return "This ymux isn't an installed app, so it can't start itself again" }
        let executable = bundle.appendingPathComponent("Contents/MacOS").appendingPathComponent(Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? "ymux")
        // Mid-install, the bundle can be briefly missing; opening it then would fail.
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return "ymux's app isn't at \(bundle.path) right now. If an update is installing, try again in a minute." }
        return nil
    }

    func restart(source: String) throws {
        if let blocker { throw YmuxError.message(blocker) }
        requestedBy = source
        let v = versions
        RestartLog.append("restart requested by \(source); running \(v.running)\(v.installed.map { ", installed \($0)" } ?? ""); \(interruptedAgents()) agent(s) working", to: log)
        // Quit a moment later, so the answer reaches the phone first. From a run loop timer,
        // not the main dispatch queue: `terminate` waits in a nested run loop for the quit's
        // main-actor task, which can't run while a main-queue block is still on the stack
        // (it hung there in the first live check).
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0.5)
    }
    /// The update banner's Restart: the Mac's own quit, questions included.
    func restartFromMac() {
        guard blocker == nil else { NSSound.beep(); return }
        requestedBy = Self.mac
        RestartLog.append("restart requested on the Mac; running \(versions.running)", to: log)
        NSApp.terminate(nil)
    }
    /// The quit was cancelled ("Keep running"): nothing will relaunch.
    func cancel() {
        guard let source = requestedBy else { return }
        requestedBy = nil
        RestartLog.append("restart requested by \(source) cancelled: ymux keeps running", to: log)
    }
    /// At the end of the quit, after everything is saved: starts the relauncher, which opens
    /// the app again once this process has exited.
    func relaunchIfRequested() {
        guard let source = requestedBy else { return }
        let environment = AppRelauncher.carriedEnvironment(ProcessInfo.processInfo.environment, dropping: [Self.restartedBy])
            .merging([Self.restartedBy: source]) { _, new in new }
        let command = AppRelauncher.openCommand(bundle: bundle, environment: environment, background: isRemote || WindowPresentation.staysBehind)
        do {
            let pid = try AppRelauncher.start(log: log, command: command)
            RestartLog.append("quit finished; relauncher \(pid) will open \(bundle.path)", to: log)
        } catch {
            RestartLog.append("couldn't start the relauncher: \(error.localizedDescription)", to: log)
            NSLog("ymux restart: %@", error.localizedDescription)
        }
    }

    /// The environment variable the relauncher sets: who asked for the restart. A restart
    /// from the phone starts behind other windows instead of taking the Mac's focus.
    static let restartedBy = "YMUX_RESTARTED_BY"
    /// Read once at launch, then removed so agents and terminals don't inherit it.
    static func takeRestartedBy() -> String? {
        guard let value = ProcessInfo.processInfo.environment[restartedBy] else { return nil }
        unsetenv(restartedBy)
        return value
    }
}
