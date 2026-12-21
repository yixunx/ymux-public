import XCTest
@testable import YmuxCore
import YmuxPairing
@testable import YmuxPhone
import YmuxProtocol

/// The phone listener over real WebSockets on loopback: who gets in, and what a
/// paired client sees.
@MainActor final class PhoneListenerTests: XCTestCase {
    nonisolated(unsafe) private var root: URL?
    override func tearDown() { if let root { try? FileManager.default.removeItem(at: root) } }

    /// Phone access on loopback, on a free port, once it accepts connections.
    private func host() async throws -> (Coordinator, PhoneAccess, HostPairing) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-phone-" + UUID().uuidString); self.root = root
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        var lead = Session(projectID: root.path, title: "Lead", workspace: root.path, manager: true); lead.threadID = "lead"
        c.state.sessions = [lead]
        _ = try c.updateGoal(managerID: lead.id, args: ["title": "From the phone", "ledger_message": "Hello"])
        let phone = PhoneAccess(model: c, ymuxVersion: "test", hosts: ["127.0.0.1"], token: HostPairing.newToken(), port: 0)
        let ready = await phone.waitUntilReady()
        XCTAssertTrue(ready, "\(phone.status)")
        return (c, phone, try XCTUnwrap(phone.pairing))
    }

    func testAPairedPhoneGetsTheHostAPI() async throws {
        let (c, phone, pairing) = try await host()
        XCTAssertEqual(pairing.endpoints.first?.absoluteString, "ws://127.0.0.1:\(pairing.port)/ymux")
        XCTAssertEqual(HostPairing(link: pairing.link), pairing, "the link round-trips")
        let connection = try await WebSocketHostConnection.open(pairing, device: "Test phone")
        let client = HostClient(timeout: 5)
        try await client.connect(connection, client: "test")
        let titles = await client.goals.values.map(\.title)
        XCTAssertEqual(titles, ["From the phone"])
        let hello = await client.hello
        XCTAssertEqual(hello?.hostID, pairing.hostID)
        XCTAssertEqual(phone.connectedDevices, 1)
        XCTAssertNotNil(phone.lastConnection)
        let goalID = try XCTUnwrap(c.state.goals?.first?.id)
        let request = UUID().uuidString
        await client.send(.reply(HostAPI.Reply(goalID: goalID, text: "Sent over the wire", requestID: request)))
        XCTAssertEqual(c.goalLedger(goalID).filter { $0.body == "Sent over the wire" }.count, 1)
        phone.enabled = false
        XCTAssertEqual(phone.status, .off)
        let start = Date()
        while await client.connected, Date().timeIntervalSince(start) < 5 { try await Task.sleep(nanoseconds: 50_000_000) }
        let still = await client.connected
        XCTAssertFalse(still, "turning access off closes connections")
    }

    func testAWrongTokenIsRefusedAndRepeatedFailuresAreBanned() async throws {
        let (_, phone, pairing) = try await host()
        var wrong = pairing; wrong.token = HostPairing.newToken()
        for _ in 0..<PhoneListener.failuresBeforeBan {
            do { _ = try await WebSocketHostConnection.open(wrong, device: "Intruder", timeout: 3); XCTFail("let in") }
            catch { XCTAssertEqual(error as? WebSocketHostConnection.Failure, .denied) }
        }
        XCTAssertNotNil(phone.lastDenied)
        // Now even the right token from this address is refused for a while.
        do { _ = try await WebSocketHostConnection.open(pairing, device: "Owner", timeout: 3); XCTFail("ban ignored") }
        catch { XCTAssertNotEqual(error as? WebSocketHostConnection.Failure, nil) }
    }

    func testASilentConnectionIsDroppedAndResetLocksOutTheOldCode() async throws {
        let (_, phone, pairing) = try await host()
        // A client that never authenticates is closed after the deadline.
        let task = URLSession.shared.webSocketTask(with: pairing.endpoints[0]); task.resume()
        let started = Date()
        let reply = try? await task.receive()
        XCTAssertLessThan(Date().timeIntervalSince(started), PhoneListener.authDeadline + 2)
        if case .string(let text)? = reply { XCTAssertTrue(text.contains("denied")) }
        let connection = try await WebSocketHostConnection.open(pairing, device: "Owner")
        let client = HostClient(timeout: 5); try await client.connect(connection)
        phone.resetPairing()
        let deadline = Date().addingTimeInterval(5)
        while await client.connected, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        let connected = await client.connected
        XCTAssertFalse(connected, "reset disconnects paired phones")
        do { _ = try await WebSocketHostConnection.open(pairing, device: "Owner", timeout: 3); XCTFail("old code works") }
        catch { XCTAssertEqual(error as? WebSocketHostConnection.Failure, .denied) }
        let fresh = try XCTUnwrap(phone.pairing)
        XCTAssertNotEqual(fresh.token, pairing.token)
        _ = try await WebSocketHostConnection.open(fresh, device: "Owner")
    }

    /// The listener accepts connections a moment after it starts. Until then there's no
    /// pairing to show and the status says so, so nothing connects too early (the
    /// v0.178.0 release run caught a test that did).
    func testNothingIsOfferedBeforeTheListenerIsReadyAndARestartIsUsableAtOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-phone-" + UUID().uuidString); self.root = root
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        let phone = PhoneAccess(model: c, ymuxVersion: "test", hosts: ["127.0.0.1"], token: HostPairing.newToken(), port: 0)
        XCTAssertEqual(phone.status, .starting)
        XCTAssertNil(phone.pairing, "no pairing to connect with before the listener is ready")
        for round in 0..<5 {
            let ready = await phone.waitUntilReady()
            XCTAssertTrue(ready, "round \(round): \(phone.status)")
            let pairing = try XCTUnwrap(phone.pairing)
            guard case .listening(_, let port) = phone.status, port == pairing.port, port != 0 else { return XCTFail("\(phone.status)") }
            let connection = try await WebSocketHostConnection.open(pairing, device: "Owner")
            connection.close()
            // Off and on again: the same applies to the new listener.
            phone.enabled = false
            XCTAssertNil(phone.pairing)
            phone.enabled = true
            XCTAssertEqual(phone.status, .starting)
        }
    }

    /// Production ymux and ymux Dev can both have Phone on: each identity has its own port.
    func testEachAppIdentityHasItsOwnDefaultPort() async throws {
        XCTAssertEqual(PhoneAccess.defaultPort(bundleIdentifier: "dev.yixunx.ymux"), 47815)
        XCTAssertEqual(PhoneAccess.defaultPort(bundleIdentifier: "dev.yixunx.ymux.dev"), 47816)
        XCTAssertEqual(PhoneAccess.defaultPort(bundleIdentifier: "dev.yixunx.ymux.preview"), 47817)
        XCTAssertEqual(PhoneAccess.defaultPort(bundleIdentifier: nil), 47815)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-phone-" + UUID().uuidString); self.root = root
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        // Off (no hosts given, not enabled), so nothing listens; only the port is read.
        let suite = "ymux-phone-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { UserDefaults().removePersistentDomain(forName: suite) }
        let dev = PhoneAccess(model: c, ymuxVersion: "test", bundleIdentifier: "dev.yixunx.ymux.dev", defaults: defaults)
        XCTAssertEqual(dev.status, .off)
        XCTAssertEqual(dev.port, 47816)
        // Instances given hosts (tests, fixture, perf probe) leave the app's settings alone.
        let probe = PhoneAccess(model: c, ymuxVersion: "test", hosts: ["127.0.0.1"], token: HostPairing.newToken(), port: 0, defaults: defaults)
        _ = await probe.waitUntilReady()
        probe.enabled = false; probe.keepAwake = true
        XCTAssertNil(defaults.object(forKey: "ymux.phone.enabled")); XCTAssertNil(defaults.object(forKey: "ymux.phone.keepAwake"))
    }

    /// When another app holds the port, Settings says so plainly and nothing half-listens.
    func testAPortInUseIsExplainedAndPhoneAccessCanStartOnceItsFree() async throws {
        let (c, first, pairing) = try await host()
        let second = PhoneAccess(model: c, ymuxVersion: "test", hosts: ["127.0.0.1"], token: HostPairing.newToken(), port: pairing.port)
        let ready = await second.waitUntilReady()
        XCTAssertFalse(ready)
        guard case .unavailable(let message) = second.status else { return XCTFail("\(second.status)") }
        XCTAssertEqual(message, "Port \(pairing.port) is already in use, probably by another ymux (production or Dev) with Phone turned on. Turn Phone off there, or quit it.")
        XCTAssertNil(second.pairing)
        // The first one still works, and once it's off the second can start.
        _ = try await WebSocketHostConnection.open(pairing, device: "Owner")
        first.enabled = false
        // The system frees the first one's port a moment later.
        var now = false
        for _ in 0..<100 where !now {
            second.enabled = false; second.enabled = true
            now = await second.waitUntilReady()
            if !now { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertTrue(now, "\(second.status)")
        XCTAssertEqual(second.pairing?.port, pairing.port)
    }

    /// Settings shows the last connection that reached the listener and what became of it.
    func testTheLastAttemptIsRecorded() async throws {
        let (_, phone, pairing) = try await host()
        XCTAssertNil(phone.lastAttempt)
        var wrong = pairing; wrong.token = HostPairing.newToken()
        _ = try? await WebSocketHostConnection.open(wrong, device: "Owner", timeout: 3)
        try await waitFor { phone.lastAttempt?.outcome == "wrong pairing code" }
        XCTAssertEqual(phone.lastAttempt?.remote, "127.0.0.1")
        _ = try await WebSocketHostConnection.open(pairing, device: "Owner")
        try await waitFor { phone.lastAttempt?.outcome == "connected (Owner)" }
    }
    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() { guard Date() < deadline else { return XCTFail("timed out") }; try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// When the phone can't connect, it says why for each address it tried.
    func testAnUnreachablePairingSaysWhyForEachAddress() async throws {
        XCTAssertEqual(WebSocketHostConnection.describe(NSError(domain: NSURLErrorDomain, code: NSURLErrorAppTransportSecurityRequiresSecureConnection)),
                       "blocked by App Transport Security (-1022)")
        XCTAssertEqual(WebSocketHostConnection.describe(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)), "can't resolve the name (-1003)")
        // A name that can't resolve, then an address where nothing listens.
        let pairing = HostPairing(name: "Mac", dnsName: "ymux-test.invalid", address: "127.0.0.1", port: 9, token: HostPairing.newToken(), hostID: UUID().uuidString)
        do { _ = try await WebSocketHostConnection.open(pairing, device: "Owner", timeout: 3); XCTFail("connected") }
        catch WebSocketHostConnection.Failure.unreachable(let details) {
            XCTAssertTrue(details.hasPrefix("ymux-test.invalid: can't resolve the name"), details)
            XCTAssertTrue(details.contains("; 127.0.0.1: connection refused"), details)
        }
    }

    func testTokensAreComparedWithoutEarlyExit() {
        XCTAssertTrue(PhoneListener.equal(Array("abc".utf8), Array("abc".utf8)))
        XCTAssertFalse(PhoneListener.equal(Array("abc".utf8), Array("abd".utf8)))
        XCTAssertFalse(PhoneListener.equal(Array("abc".utf8), Array("abcd".utf8)))
        XCTAssertFalse(PhoneListener.equal([], Array("a".utf8)))
        XCTAssertEqual(HostPairing.newToken().count, 43, "256 bits, base64url")
    }
}
