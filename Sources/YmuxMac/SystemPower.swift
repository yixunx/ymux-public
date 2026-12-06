#if os(macOS)
import Darwin
import Foundation
import Network

/// Whether the Mac is fully awake or in a maintenance wake (DarkWake), for waking hibernated agents
/// and sending them work (#405, #412). In a DarkWake (Power Nap, a maintenance wake) only the CPU,
/// disk and network run, with no display: on battery for seconds, on AC power for up to hours. A
/// process started then may not connect before the Mac sleeps again, and the model API may not be
/// reachable. `pmset -g log` writes these capabilities as `[CDN]` for a DarkWake and `[CDNVA]` for a
/// full wake.
///
/// The current capabilities come from IOKit's `IOPMConnectionGetSystemCapabilities`, which isn't in
/// the public headers (`IOPMLibPrivate.h`), so it's looked up at run time; it returned `0x1f`
/// (CPU, video, audio, network, disk) fully awake on macOS 27.2. A display that sleeps while the Mac
/// stays awake isn't a capability change. Without the function the answer is unknown (nil), and
/// wakes go ahead as before.
public enum SystemPower {
    private typealias Capabilities = @convention(c) () -> UInt32
    private static let capabilities: Capabilities? = {
        guard let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let symbol = dlsym(iokit, "IOPMConnectionGetSystemCapabilities") else { return nil }
        return unsafeBitCast(symbol, to: Capabilities.self)
    }()
    /// `kIOPMCapabilityCPU` and `kIOPMCapabilityVideo`.
    static let cpu: UInt32 = 0x1, video: UInt32 = 0x2

    /// True fully awake, false in a DarkWake, nil when it can't be told.
    public static func fullyAwake() -> Bool? { capabilities.flatMap { fullyAwake(capabilities: $0()) } }
    /// A wake with the CPU and no video is a DarkWake; none at all (going to sleep) isn't awake either.
    static func fullyAwake(capabilities: UInt32) -> Bool { capabilities & cpu != 0 && capabilities & video != 0 }

    /// Tells `changed`, on the main actor, whether the Mac has a usable network path: now, and at each
    /// change (#412). The caller keeps the returned monitor for as long as it wants to hear.
    public static func watchNetwork(_ changed: @escaping @MainActor (Bool) -> Void) -> AnyObject {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            Task { @MainActor in changed(online) }
        }
        monitor.start(queue: DispatchQueue(label: "ymux.network-path", qos: .utility))
        return monitor
    }
}
#endif
