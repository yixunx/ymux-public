import SwiftUI
import YmuxCore
import YmuxProtocol

/// Parts of the app that a build can leave out (#310), which the executable (`Sources/YmuxMain`)
/// passes to `AppMain.run`. There's one: phone access. This module is the same in every build, so
/// building the app with and without phone access compiles it once.
package struct AppExtensions {
    /// At launch: starts what this build has and returns its Settings tabs.
    /// `restarter` is how the app restarts itself (`host.restart`, #289).
    package typealias Start = @MainActor (_ model: Coordinator, _ version: String, _ restarter: HostRestarter) -> [SettingsPane]
    /// The perf probe's `YMUX_PERF_PHONE`: a host API connection made as the iPhone app makes one.
    /// `stop` ends it. Throws when it can't connect, or in a build without phone access.
    package typealias ProbeConnection = @MainActor (_ model: Coordinator) async throws -> (service: HostService, connection: HostConnection, stop: @MainActor () -> Void)
    package let start: Start
    package let probeConnection: ProbeConnection
    package init(start: @escaping Start, probeConnection: @escaping ProbeConnection) {
        self.start = start; self.probeConnection = probeConnection
    }
    /// Set by `AppMain.run` before the app starts; without it (the tests), a build with no extensions.
    @MainActor static var current = AppExtensions(start: { _, _, _ in [] }, probeConnection: { _ in throw YmuxError.message("no app extensions") })
}
