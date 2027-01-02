import SwiftUI
import YmuxApp
import YmuxCore
import YmuxProtocol
#if YMUX_PHONE
import YmuxPairing
import YmuxPhone
#endif

/// The ymux executable: the app (`YmuxApp`) plus what this build adds to it.
///
/// Phone access (#310) lets the iPhone app reach this Mac (docs/ios.md). The default build links it
/// (the YmuxPhone and YmuxPairing modules); a build made with `YMUX_NO_PHONE=1` (docs/development.md,
/// "Builds without phone access") has neither, and then nothing here does anything: Settings has no
/// tab for it and nothing listens. What a build with it saved (its `ymux.phone.*` defaults and
/// `<data>/phone-token`) stays as it was. This is the only file in the app that names those
/// modules and the only one that tests `YMUX_PHONE` (Package.swift defines it); keep it small, since
/// it's all that is compiled again for the other variant.
@main struct YmuxMain {
    @MainActor static func main() {
        AppMain.run(AppExtensions(start: startExtensions, probeConnection: probeConnection))
    }

    /// Phone access is off until it's turned on in its tab, and while off it holds no listener or host service.
    @MainActor static func startExtensions(model: Coordinator, version: String, restarter: HostRestarter) -> [SettingsPane] {
        #if YMUX_PHONE
        let phone = PhoneAccess(model: model, ymuxVersion: version)
        phone.restarter = restarter
        model.phoneKeepAwake = { [weak phone] enabled in
            guard let phone, phone.enabled else { return nil }
            if let enabled { phone.keepAwake = enabled }
            return phone.keepAwake
        }
        return [SettingsPane(id: "phone", title: "Phone", systemImage: "iphone", tint: .green, keywords: "iphone ios mobile", entries: [
            SettingsEntry("Allow phone connections", "iphone ios tailscale pairing qr code"),
            SettingsEntry("Keep this Mac awake while on power", "sleep phone iphone"),
        ]) { AnyView(PhoneSettings(phone: phone)) }]
        #else
        return []
        #endif
    }

    /// Through phone access on loopback with its real WebSocket listener; `stop` turns that phone
    /// access off again. Only the perf probe calls it, which release builds compile out.
    @MainActor static func probeConnection(model: Coordinator) async throws -> (service: HostService, connection: HostConnection, stop: @MainActor () -> Void) {
        #if YMUX_PHONE && (DEBUG || YMUX_PROBE)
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
        throw YmuxError.message("this build has no phone access (YMUX_NO_PHONE) or no perf probe")
        #endif
    }
}
