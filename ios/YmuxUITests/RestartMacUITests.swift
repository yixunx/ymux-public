import XCTest

/// Restarting the Mac's ymux from the phone (#289) against `ymux-probe --phone-fixture`,
/// whose restart stops its listener and starts it again two seconds later as a new instance
/// of the "installed" version. Same environment as PhoneFlowUITests (YMUX_PAIRING, YMUX_CONTROL).
final class RestartMacUITests: FixtureUITestCase {
    // A Mac that doesn't come back is given up on sooner than a real one.
    override var launchEnvironment: [String: String] { ["YMUX_RESTART_TIMEOUT": "12"] }
    /// testRestartARealMac's Mac isn't the fixture: nothing to reset.
    override var resetsFixture: Bool { Self.environment["YMUX_REAL_MAC"] != "1" }

    override func setUpWithError() throws {
        if name.contains("testRestartARealMac") {
            try XCTSkipIf(Self.environment["YMUX_REAL_MAC"] != "1", "Run with YMUX_REAL_MAC=1 and a real Mac's YMUX_PAIRING")
        }
        try super.setUpWithError()
    }

    /// Every label under an identifier (a row's text and value are separate elements).
    private func labels(_ id: String) -> String { app.descendants(matching: .any).matching(identifier: id).allElementsBoundByIndex.map(\.label).joined(separator: " | ") }
    /// The status row in the open connection sheet (the top bar's icon is behind it).
    private func sheetStatus(_ prefix: String, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if app.descendants(matching: .any).matching(identifier: "connectionStatus").allElementsBoundByIndex.contains(where: { $0.label.hasPrefix(prefix) }) { return true }
            usleep(200_000)
        } while Date() < deadline
        return false
    }
    private func restarts() -> Int { Int(call("/restarts")) ?? -1 }
    /// Reconnects the phone, so it reads `hello` (and its features) again.
    private func reconnect() throws {
        XCTAssertEqual(call("/stop"), "stopped")
        XCTAssertNotNil(status("Offline"))
        XCTAssertEqual(call("/start"), "started")
        _ = try XCTUnwrap(status("Connected to ", timeout: 30))
    }

    func testRestartAsksThenTheMacComesBackAsTheNewVersion() throws {
        XCTAssertEqual(call("/installed", ["version": "0.196.0 (build 2)"]), "installed 0.196.0 (build 2)")
        try XCTUnwrap(status("Connected to ")).tap()
        // The connection sheet: the Mac's version, the update waiting, and Restart.
        XCTAssertTrue(element("macVersion").waitForExistence(timeout: 10))
        XCTAssertTrue(element("updateInstalled").waitForExistence(timeout: 10), "an installed update shows before asking")
        XCTAssertTrue(app.staticTexts["0.196.0 (build 2) is installed. Restart ymux to use it."].exists)
        shot("r01_connection_sheet_update_installed")

        // The question: what starts and which agents it interrupts. Cancel does nothing.
        let before = restarts()
        app.buttons["restartMac"].tap()
        XCTAssertTrue(app.navigationBars["Restart ymux"].waitForExistence(timeout: 10))
        XCTAssertTrue(labels("restartVersions").contains("It starts 0.196.0 (build 2), the version now installed"), labels("restartVersions"))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label ENDSWITH 'agents are working'")).firstMatch.exists, "the fixture's running agents are listed")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'restartAgent-'")).firstMatch.exists, "each agent is a row")
        XCTAssertTrue(app.buttons["Interrupt and Restart"].exists)
        shot("r02_restart_question")
        app.buttons["cancelRestart"].tap()
        XCTAssertEqual(restarts(), before, "Cancel restarts nothing")

        // Restart: the phone says it's restarting, then that it's back, on the new version.
        app.buttons["restartMac"].tap()
        XCTAssertTrue(app.buttons["confirmRestart"].waitForExistence(timeout: 10))
        app.buttons["confirmRestart"].tap()
        XCTAssertTrue(element("restartProgress").waitForExistence(timeout: 5), "restarting")
        XCTAssertTrue(sheetStatus("Restarting ymux on ", timeout: 2), "not a red Offline while it restarts")
        shot("r03_restarting")
        XCTAssertTrue(element("restartDone").waitForExistence(timeout: 30), "back as a new instance")
        XCTAssertTrue(labels("restartDone").contains("0.196.0 (build 2)"), labels("restartDone"))
        XCTAssertTrue(labels("macVersion").contains("0.196.0 (build 2)"), labels("macVersion"))
        XCTAssertFalse(element("updateInstalled").exists, "nothing newer installed now")
        XCTAssertTrue(sheetStatus("Connected to "))
        XCTAssertEqual(restarts(), before + 1, "exactly one restart")
        shot("r04_restarted")
    }

    func testAnOlderMacAndOneThatDoesntComeBack() throws {
        // An older Mac: Restart is there but off, with what to do.
        XCTAssertEqual(call("/withhold", ["features": "host.restart"]), "withheld host.restart")
        try reconnect()
        try XCTUnwrap(status("Connected to ")).tap()
        XCTAssertTrue(app.buttons["restartMac"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["restartMac"].isEnabled)
        XCTAssertTrue(app.staticTexts["Update ymux on your Mac to restart it from here."].exists)
        shot("r05_older_mac")
        app.buttons["Done"].tap()

        // A Mac that quits and doesn't open again: the phone stops waiting and says so,
        // and still notices when ymux is opened later.
        XCTAssertEqual(call("/withhold", ["features": ""]), "withheld ")
        try reconnect()
        XCTAssertEqual(call("/restart-stays-down", ["on": "1"]), "stays down true")
        try XCTUnwrap(status("Connected to ")).tap()
        XCTAssertTrue(app.buttons["restartMac"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["restartMac"].isEnabled)
        let before = restarts()
        app.buttons["restartMac"].tap()
        XCTAssertTrue(app.buttons["confirmRestart"].waitForExistence(timeout: 10))
        app.buttons["confirmRestart"].tap()
        XCTAssertTrue(element("restartFailed").waitForExistence(timeout: 30), "gives up after the timeout")
        XCTAssertTrue(labels("restartFailed").contains("hasn't come back"), labels("restartFailed"))
        XCTAssertEqual(restarts(), before + 1)
        shot("r06_didnt_come_back")
        XCTAssertEqual(call("/start"), "started")
        XCTAssertTrue(element("restartDone").waitForExistence(timeout: 40), "opened later: the restart is done after all")
        shot("r07_came_back_later")
    }

    /// A real Mac's ymux (ymux Dev on isolated data, docs/ios.md): YMUX_REAL_MAC=1 and
    /// YMUX_PAIRING its pairing link; YMUX_CONTROL is unused. Restarts it for real, so it
    /// never runs with the fixture tests.
    func testRestartARealMac() throws {
        try XCTUnwrap(status("Connected to ", timeout: 30)).tap()
        XCTAssertTrue(element("macVersion").waitForExistence(timeout: 10))
        _ = element("updateInstalled").waitForExistence(timeout: 10)
        shot("m01_real_mac_connection")
        app.buttons["restartMac"].tap()
        XCTAssertTrue(app.buttons["confirmRestart"].waitForExistence(timeout: 10))
        shot("m02_real_mac_question")
        app.buttons["confirmRestart"].tap()
        XCTAssertTrue(sheetStatus("Restarting ymux on ", timeout: 3))
        shot("m03_real_mac_restarting")
        XCTAssertTrue(element("restartDone").waitForExistence(timeout: 90), "back as a new instance")
        XCTAssertTrue(sheetStatus("Connected to "))
        shot("m04_real_mac_restarted")
    }
}
