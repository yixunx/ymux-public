import Foundation
import Network
import Observation
import IOKit.ps
import IOKit.pwr_mgt
import SystemConfiguration
import YmuxCore
import YmuxPairing
import YmuxProtocol

/// This Mac's Tailscale addresses, read from its interfaces: IPv4 in 100.64.0.0/10
/// and IPv6 in fd7a:115c:a1e0::/48, the ranges Tailscale assigns.
public struct TailscaleAddresses: Equatable, Sendable {
    public var ipv4: [String] = []
    public var ipv6: [String] = []
    public var all: [String] { ipv4 + ipv6 }

    public static func current() -> TailscaleAddresses {
        var result = TailscaleAddresses()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, (Int32(entry.pointee.ifa_flags) & IFF_UP) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(address.pointee.sa_len)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                let parts = text.split(separator: ".").compactMap { Int($0) }
                if parts.count == 4, parts[0] == 100, (64...127).contains(parts[1]) { result.ipv4.append(text) }
            case AF_INET6:
                if text.lowercased().hasPrefix("fd7a:115c:a1e0:") { result.ipv6.append(text) }
            default: break
            }
        }
        return result
    }

    /// The MagicDNS name, from the Tailscale command-line tool when it's installed.
    public static func dnsName() -> String? {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        guard let tool = candidates.first(where: FileManager.default.isExecutableFile) else { return nil }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool); process.arguments = ["status", "--json", "--peers=false"]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = DispatchTime.now() + 3
        DispatchQueue.global().asyncAfter(deadline: deadline) { if process.isRunning { process.terminate() } }
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let me = json["Self"] as? [String: Any],
              var name = me["DNSName"] as? String, !name.isEmpty else { return nil }
        if name.hasSuffix(".") { name.removeLast() }
        return name
    }
}

/// Phone connections to this Mac (Settings → Phone). Off by default. While on, it
/// listens on this Mac's Tailscale addresses only, lets in a client that presents the
/// pairing token, and serves it the host API (`HostService`). While off it holds no
/// listener, no host service and no timers, so it costs nothing.
@MainActor @Observable public final class PhoneAccess {
    public enum Status: Equatable {
        case off
        case starting
        case listening(addresses: [String], port: Int)
        case unavailable(String)
    }
    /// Each app identity has its own port, so production ymux and ymux Dev (and Preview)
    /// can have Phone on at the same time; a pairing link carries the port.
    public static func defaultPort(bundleIdentifier: String?) -> Int {
        switch bundleIdentifier {
        case "dev.yixunx.ymux.dev": 47816
        case "dev.yixunx.ymux.preview": 47817
        default: 47815
        }
    }
    static let enabledKey = "ymux.phone.enabled", keepAwakeKey = "ymux.phone.keepAwake", lastConnectionKey = "ymux.phone.lastConnection", portKey = "ymux.phone.port"

    public private(set) var status: Status = .off
    public private(set) var connectedDevices = 0
    public private(set) var lastConnection: Date?
    public private(set) var lastDenied: Date?
    /// The last connection that reached the listener: from where, when, and what became of it.
    public struct Attempt: Equatable, Sendable { public let remote: String; public let at: Date; public let outcome: String }
    public private(set) var lastAttempt: Attempt?
    public private(set) var pairing: HostPairing?
    /// Whether this Mac is now prevented from sleeping when idle.
    public private(set) var holdingAwake = false

    public var enabled: Bool { didSet { settings?.set(enabled, forKey: Self.enabledKey); enabled ? start() : stop() } }
    public var keepAwake: Bool { didSet { settings?.set(keepAwake, forKey: Self.keepAwakeKey); updateAwake() } }

    @ObservationIgnored private let model: Coordinator
    /// The version `hello` reports; the fixture host changes it to act out an update.
    @ObservationIgnored public var ymuxVersion: String
    /// How the app restarts itself (`host.restart`, #289): the Mac app's, nil elsewhere.
    @ObservationIgnored public var restarter: HostRestarter? { didSet { service?.restarter = restarter } }
    /// The host service phones are connected to, while access is on.
    @ObservationIgnored public private(set) var service: HostService?
    @ObservationIgnored private var listener: PhoneListener?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var addresses = TailscaleAddresses()
    @ObservationIgnored private var assertion: IOPMAssertionID = 0
    @ObservationIgnored private var powerTimer: Timer?
    @ObservationIgnored private var hostOverride: [String]?
    @ObservationIgnored private var tokenOverride: String?
    @ObservationIgnored private var portOverride: Int?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let bundleIdentifier: String?
    /// Where the Phone settings live; nil when hosts were given.
    @ObservationIgnored private let settings: UserDefaults?
    @ObservationIgnored private var startedHosts: [String] = []
    @ObservationIgnored private var startedToken = ""
    @ObservationIgnored private var pendingDNSName: String?
    @ObservationIgnored private var readyWaiters: [CheckedContinuation<Bool, Never>] = []

    public var port: Int {
        if let portOverride { return portOverride }
        let p = settings?.integer(forKey: Self.portKey) ?? 0; return (1024...65535).contains(p) ? p : Self.defaultPort(bundleIdentifier: bundleIdentifier)
    }

    /// `hosts` and `token` replace the Tailscale addresses and the stored token; only
    /// the fixture host (`ymux-probe --phone-fixture`) and the perf probe pass them.
    public init(model: Coordinator, ymuxVersion: String, hosts: [String]? = nil, token: String? = nil, port: Int? = nil,
                bundleIdentifier: String? = Bundle.main.bundleIdentifier, defaults: UserDefaults = .standard) {
        self.bundleIdentifier = bundleIdentifier
        self.model = model; self.ymuxVersion = ymuxVersion; hostOverride = hosts; tokenOverride = token; portOverride = port
        // Given hosts (tests, the fixture host, the perf probe) nothing is read or saved,
        // so they never change the app's own Phone settings.
        settings = hosts == nil ? defaults : nil
        enabled = hosts != nil || defaults.bool(forKey: Self.enabledKey)
        keepAwake = hosts == nil && defaults.bool(forKey: Self.keepAwakeKey)
        lastConnection = settings?.object(forKey: Self.lastConnectionKey) as? Date
        if enabled { start() }
    }

    // MARK: Token

    /// `<data>/phone-token`, readable only by the user.
    private var tokenFile: URL { model.directory.appendingPathComponent("phone-token") }
    private func storedToken() -> String {
        if let tokenOverride { return tokenOverride }
        if let text = try? String(contentsOf: tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), text.count >= 43 { return text }
        return writeNewToken()
    }
    @discardableResult private func writeNewToken() -> String {
        let token = HostPairing.newToken()
        FileManager.default.createFile(atPath: tokenFile.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
        return token
    }

    /// "Reset pairing": a new token; paired phones are disconnected and must scan again.
    public func resetPairing() {
        let token: String
        if tokenOverride != nil { token = HostPairing.newToken(); tokenOverride = token } else { token = writeNewToken() }
        listener?.rotate(token: token)
        connectedDevices = 0
        pairing?.token = token
    }

    // MARK: Listening

    private func start() {
        guard listener == nil else { return }
        status = .starting
        let hosts = hostOverride ?? TailscaleAddresses.current().all
        addresses = hostOverride == nil ? TailscaleAddresses.current() : TailscaleAddresses(ipv4: hosts)
        guard !hosts.isEmpty else {
            status = .unavailable("Tailscale isn't connected on this Mac. Open Tailscale and sign in; ymux listens only on its addresses.")
            watchNetwork(); return
        }
        let service = self.service ?? HostService(model: model, hostName: (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac", ymuxVersion: ymuxVersion)
        service.restarter = restarter
        self.service = service
        let token = storedToken()
        generation += 1
        let generation = self.generation
        let listener = PhoneListener(token: token, hostID: service.hostID, onConnection: { connection, device in
            Task { @MainActor [weak self] in
                guard let self, let service = self.service else { connection.close(); return }
                service.serve(connection, caller: .human(via: "tailscale", identity: "phone"))
                _ = device
            }
        }, onEvent: { event in
            Task { @MainActor [weak self] in
                // A stopped listener's late events don't belong to the current one.
                guard let self, self.generation == generation else { return }
                self.handle(event)
            }
        })
        do { try listener.start(hosts: hosts, port: UInt16(port)) }
        catch { status = .unavailable(error.localizedDescription); finishWaiting(); return }
        self.listener = listener
        // Status and pairing appear once the listener accepts connections (`handle(.ready)`):
        // a phone that connects before then would be refused.
        startedHosts = hosts; startedToken = token
        if hostOverride == nil {
            Task.detached { let name = TailscaleAddresses.dnsName(); await MainActor.run { [weak self] in self?.pendingDNSName = name; self?.pairing?.dnsName = name } }
        }
        watchNetwork()
        updateAwake()
    }

    private func stop() {
        generation += 1
        listener?.stop(); listener = nil
        monitor?.cancel(); monitor = nil
        service = nil
        status = .off; connectedDevices = 0; pairing = nil
        updateAwake()
        finishWaiting()
    }

    private func handle(_ event: PhoneListener.Event) {
        switch event {
        case .ready(let port):
            guard let service else { return }
            status = .listening(addresses: startedHosts, port: Int(port))
            let dnsName = pairing?.dnsName
            pairing = HostPairing(name: service.hostName, dnsName: dnsName ?? pendingDNSName, address: addresses.ipv4.first ?? startedHosts[0], port: Int(port),
                                  token: startedToken, hostID: service.hostID)
            finishWaiting()
        case .failed(let message):
            // Close the other addresses' listeners too: phone access is either on or not.
            generation += 1; listener?.stop(); listener = nil
            status = .unavailable(message); finishWaiting()
        case .authenticated:
            connectedDevices = listener?.connectionCount ?? connectedDevices + 1
            lastConnection = Date(); settings?.set(lastConnection, forKey: Self.lastConnectionKey)
        case .closed: connectedDevices = listener?.connectionCount ?? max(0, connectedDevices - 1)
        case .denied: lastDenied = Date()
        case .attempt(let remote, let outcome): lastAttempt = Attempt(remote: remote, at: Date(), outcome: outcome)
        }
    }

    /// Waits until phone access is listening (true), or has failed or been turned off (false).
    public func waitUntilReady(timeout: TimeInterval = 10) async -> Bool {
        if case .listening = status { return true }
        guard case .starting = status else { return false }
        return await withCheckedContinuation { continuation in
            readyWaiters.append(continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finishWaiting()
            }
        }
    }
    private func finishWaiting() {
        let listening: Bool = { if case .listening = status { true } else { false } }()
        let waiters = readyWaiters; readyWaiters = []
        for waiter in waiters { waiter.resume(returning: listening) }
    }

    /// Restarts on a Tailscale address change (it reconnected, or was signed out).
    private func watchNetwork() {
        guard monitor == nil, hostOverride == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { _ in
            Task { @MainActor [weak self] in
                guard let self, self.enabled, TailscaleAddresses.current() != self.addresses || self.listener == nil else { return }
                self.listener?.stop(); self.listener = nil
                self.start()
            }
        }
        monitor.start(queue: DispatchQueue(label: "ymux.phone-path", qos: .utility))
        self.monitor = monitor
    }

    // MARK: Staying awake

    /// While phone access is on and the Mac runs on power adapter, prevent idle sleep.
    /// Closing the lid still sleeps the Mac.
    private func updateAwake() {
        let wanted = enabled && keepAwake && listener != nil
        if wanted, powerTimer == nil {
            powerTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in MainActor.assumeIsolated { [weak self] in self?.applyAwake() } }
        } else if !wanted { powerTimer?.invalidate(); powerTimer = nil }
        applyAwake()
    }
    private func applyAwake() {
        let onAC = (IOPSGetProvidingPowerSourceType(IOPSCopyPowerSourcesInfo()?.takeRetainedValue())?.takeUnretainedValue() as String?) == kIOPMACPowerKey
        let hold = enabled && keepAwake && listener != nil && onAC
        if hold, assertion == 0 {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "ymux phone access is on" as CFString, &id) == kIOReturnSuccess { assertion = id }
        } else if !hold, assertion != 0 { IOPMAssertionRelease(assertion); assertion = 0 }
        holdingAwake = assertion != 0
    }
}
