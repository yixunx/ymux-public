import SwiftUI
import YmuxCore
import YmuxProtocol
#if YMUX_PHONE
import YmuxPairing
import YmuxPhone
#endif

/// Parts of the app that a build can leave out (#310). There's one: phone access, which lets
/// the iPhone app reach this Mac (docs/ios.md). The default build links it (the YmuxPhone and
/// YmuxPairing modules); a build made with `YMUX_NO_PHONE=1` (docs/development.md, "Builds
/// without phone access") has neither, and then nothing here does anything: Settings has no
/// tab for it and nothing listens. What a build with it saved (its `ymux.phone.*` defaults and
/// `<data>/phone-token`) stays as it was. This is the only file in the app that names those
/// modules and the only one that tests `YMUX_PHONE` (Package.swift defines it).
@MainActor enum AppExtensions {
    /// At launch: starts what this build has and returns its Settings tabs. Phone access is
    /// off until it's turned on in its tab, and while off it holds no listener or host service.
    /// `restarter` is how the app restarts itself (`host.restart`, #289).
    static func start(model: Coordinator, version: String, restarter: HostRestarter) -> [SettingsPane] {
        #if YMUX_PHONE
        let phone = PhoneAccess(model: model, ymuxVersion: version)
        phone.restarter = restarter
        return [SettingsPane(id: "phone", title: "Phone", systemImage: "iphone") { AnyView(PhoneSettings(phone: phone)) }]
        #else
        return []
        #endif
    }

    #if DEBUG || YMUX_PROBE
    /// The perf probe's `YMUX_PERF_PHONE`: a host API connection made as the iPhone app makes
    /// one, through phone access on loopback with its real WebSocket listener. `stop` turns
    /// that phone access off again. Throws when it can't connect, or in a build without it.
    static func probeConnection(model: Coordinator) async throws -> (service: HostService, connection: HostConnection, stop: @MainActor () -> Void) {
        #if YMUX_PHONE
        let access = PhoneAccess(model: model, ymuxVersion: "probe", hosts: ["127.0.0.1"], token: HostPairing.newToken(), port: 47950)
        guard await access.waitUntilReady(), let pairing = access.pairing, let service = access.service else {
            access.enabled = false
            throw YmuxError.message("phone access didn't start: \(access.status)")
        }
        do {
            let connection = try await WebSocketHostConnection.open(pairing, device: "perf probe")
            return (service, connection, { access.enabled = false })
        } catch { access.enabled = false; throw error }
        #else
        throw YmuxError.message("this build has no phone access (YMUX_NO_PHONE)")
        #endif
    }
    #endif
}
