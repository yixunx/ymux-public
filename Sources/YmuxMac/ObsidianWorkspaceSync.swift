import AppKit
import Foundation
import YmuxCore

/// Mirrors xmux: background CLI delivery, serialized latest-selection wins, and
/// a focus-safe URL fallback only once the user activates Obsidian.
@MainActor public final class ObsidianWorkspaceSync {
    typealias Completion = (Bool) -> Void
    private let startCLI: (ObsidianProjectTarget, @escaping Completion) -> Bool
    private let isActive: () -> Bool
    private let openURL: (URL) -> Void
    private let delay: UInt64
    private var observer: NSObjectProtocol?
    private var debounce: Task<Void, Never>?
    private var desired: ObsidianProjectTarget?
    private var pending: ObsidianProjectTarget?
    private var generation = 0
    private var running = false

    public convenience init() {
        self.init(delay: 200_000_000, startCLI: Self.launchCLI,
                  isActive: { Self.application()?.isActive == true }, openURL: Self.open)
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == "md.obsidian" else { return }
            Task { @MainActor in self?.obsidianActivated() }
        }
    }
    init(delay: UInt64, startCLI: @escaping (ObsidianProjectTarget, @escaping Completion) -> Bool,
         isActive: @escaping () -> Bool, openURL: @escaping (URL) -> Void) {
        self.delay = delay; self.startCLI = startCLI; self.isActive = isActive; self.openURL = openURL
    }
    deinit {
        debounce?.cancel()
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
    public func select(projectPath: String?) {
        select(target: projectPath.flatMap { ObsidianProjectTarget.resolve(projectPath: $0) })
    }
    /// A remote host's project switches to its synced copy's workspace in `vaults` (#292).
    /// One this Mac doesn't have yet switches nothing, as a local project outside a vault does.
    public func select(remoteProjectPath: String?, vaults: @autoclosure () -> LocalObsidianVaults) {
        select(target: remoteProjectPath.flatMap { ObsidianProjectTarget.resolve(remoteProjectPath: $0, vaults: vaults()) })
    }
    func select(target: ObsidianProjectTarget?) {
        guard target != desired else { return }
        generation += 1; desired = target; pending = target; debounce?.cancel()
        guard target != nil else { return }
        debounce = Task { [weak self, delay] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self?.debounce = nil; self?.deliver()
        }
    }
    func obsidianActivated() {
        guard !running, isActive(), let target = pending else { return }
        debounce?.cancel(); debounce = nil; pending = nil; openURL(target.url)
    }
    private func deliver() {
        guard !running, let target = pending else { return }
        let request = generation
        pending = nil; running = true
        let started = startCLI(target) { [weak self] success in
            guard let self else { return }
            self.running = false
            if !success && request == self.generation && self.pending == nil { self.pending = target }
            if request != self.generation { if self.debounce == nil { self.deliver() } }
            else if !success { self.obsidianActivated() }
        }
        if !started {
            running = false
            if request == generation { pending = target }
            obsidianActivated()
        }
    }
    private static func application() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "md.obsidian").first { !$0.isTerminated }
    }
    private static func open(_ url: URL) {
        let config = NSWorkspace.OpenConfiguration(); config.activates = false
        NSWorkspace.shared.open(url, configuration: config, completionHandler: nil)
    }
    private static func launchCLI(_ target: ObsidianProjectTarget, completion: @escaping Completion) -> Bool {
        guard let bundle = application()?.bundleURL, let arguments = target.cliArguments else { return false }
        let executable = bundle.appendingPathComponent("Contents/MacOS/obsidian-cli")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return false }
        let process = Process(); process.executableURL = executable; process.arguments = arguments
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        process.terminationHandler = { child in
            let success = child.terminationReason == .exit && child.terminationStatus == 0
            Task { @MainActor in completion(success) }
        }
        do { try process.run(); return true } catch { return false }
    }
}
