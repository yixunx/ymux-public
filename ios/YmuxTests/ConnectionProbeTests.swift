import XCTest
import YmuxPairing
import YmuxProtocol
@testable import ymux

/// Connects to a real host from inside the app, under the app's own App Transport
/// Security settings, and prints what each address does. Skipped unless
/// YMUX_PROBE_LINK (TEST_RUNNER_YMUX_PROBE_LINK) holds a pairing link (docs/ios.md).
final class ConnectionProbeTests: XCTestCase {
    func testConnectWithAPairingLink() async throws {
        // Run on purpose, with a link; skipped in the usual run (#299).
        try XCTSkipIf(ProcessInfo.processInfo.environment["YMUX_PROBE_LINK"] == nil, "Run with TEST_RUNNER_YMUX_PROBE_LINK set to a pairing link")
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["YMUX_PROBE_LINK"].flatMap { HostPairing(link: $0) } as HostPairing?,
                                 "set TEST_RUNNER_YMUX_PROBE_LINK")
        for url in link.endpoints {
            do {
                let connection = try await WebSocketHostConnection.open(url, token: link.token, device: "probe", timeout: 6)
                print("PROBE \(url.absoluteString): connected"); connection.close()
            } catch { print("PROBE \(url.absoluteString): \(error)") }
        }
        do { let c = try await WebSocketHostConnection.open(link, device: "probe", timeout: 6); print("PROBE pairing: connected"); c.close() }
        catch { print("PROBE pairing: \(error)") }
    }
}
