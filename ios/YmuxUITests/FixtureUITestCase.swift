import XCTest

/// Shared setup for the UI tests that run against `ymux-probe --phone-fixture` (docs/ios.md).
/// The fixture's pairing link and control URL come from the environment: YMUX_PAIRING and
/// YMUX_CONTROL (xcodebuild passes TEST_RUNNER_… ones).
///
/// Every test starts alike, whatever ran before it (#299): the fixture starts over (`/reset`),
/// and the app launches with YMUX_RESET=1 (no pairing, cache or remembered settings) and
/// YMUX_PAIR, which pairs it without typing the link. PhoneFlowUITests still pairs through
/// the pairing screen.
///
/// Screenshots are opt-in: with YMUX_SHOTS=1 `shot` attaches them and `appearances` adds dark,
/// so the light/dark tours run; without it the tests check behaviour in light appearance only.
class FixtureUITestCase: XCTestCase {
    var app: XCUIApplication!
    var control: URL!
    var pairing: String!

    static let environment = ProcessInfo.processInfo.environment
    /// YMUX_SHOTS=1: take screenshots, in light and dark where a test tours both.
    static let shots = environment["YMUX_SHOTS"] == "1"
    /// The appearances a test tours: light, and dark too when taking screenshots.
    var appearances: [(XCUIDevice.Appearance, String)] { Self.shots ? [(.light, "light"), (.dark, "dark")] : [(.light, "light")] }
    /// YMUX_SHOT_SUFFIX (e.g. "dark"): screenshots in the simulator's own appearance, set with
    /// `xcrun simctl ui <device> appearance dark` before the run, so setup doesn't switch it to
    /// light. On an iOS 26.5 simulator setting `XCUIDevice.appearance` to dark had no effect (#302).
    static let shotSuffix = environment["YMUX_SHOT_SUFFIX"]

    // MARK: What a test class changes

    /// The tab to open once paired; nil stays where a new install opens (the Manager tab, #280).
    var startTab: String? { "Needs you" }
    /// More launch environment for the app.
    var launchEnvironment: [String: String] { [:] }
    /// Pair by pasting the link on the pairing screen, as a person does, instead of YMUX_PAIR.
    var pairsOnThePairingScreen: Bool { false }
    /// Start the fixture over before the test. Off only for a real Mac (RestartMacUITests).
    var resetsFixture: Bool { true }
    /// Runs after the fixture starts over and before the app launches, e.g. to add goals.
    func prepareFixture() throws {}

    // MARK: Setup

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        let env = Self.environment
        try XCTSkipIf(env["YMUX_UNREACHABLE_PAIRING"] != nil, "This run is for OfflineDetailsUITests")
        let pairing = env["YMUX_PAIRING"], control = env["YMUX_CONTROL"].flatMap(URL.init(string:))
        try XCTSkipIf(pairing == nil || control == nil, "Run with YMUX_PAIRING and YMUX_CONTROL from ymux-probe --phone-fixture (docs/ios.md)")
        self.pairing = pairing; self.control = control
        if resetsFixture { XCTAssertEqual(call("/reset"), "reset", "the fixture starts over") }
        if Self.shotSuffix == nil { XCUIDevice.shared.appearance = .light }
        try prepareFixture()
        app = XCUIApplication()
        app.launchEnvironment["YMUX_RESET"] = "1"
        if !pairsOnThePairingScreen { app.launchEnvironment["YMUX_PAIR"] = pairing }
        for (key, value) in launchEnvironment { app.launchEnvironment[key] = value }
        app.launch()
        if pairsOnThePairingScreen {
            let field = app.textFields["pairingLink"]
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap(); field.typeText(self.pairing)
            app.buttons["pairButton"].tap()
        }
        if let startTab {
            let tab = app.tabBars.buttons[startTab]
            if tab.waitForExistence(timeout: 10) { tab.tap() }
        }
    }

    override func tearDown() {
        if Self.shotSuffix == nil { XCUIDevice.shared.appearance = .light }
        super.tearDown()
    }

    // MARK: Helpers

    /// A request to the fixture's control port; the body, or "" if it didn't answer in 10 s.
    @discardableResult func call(_ path: String, _ query: [String: String] = [:]) -> String {
        var c = URLComponents(url: control.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        let done = DispatchSemaphore(value: 0)
        final class Body: @unchecked Sendable { var text = "" }
        let body = Body()
        URLSession.shared.dataTask(with: c.url!) { data, _, _ in body.text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""; done.signal() }.resume()
        _ = done.wait(timeout: .now() + 10)
        return body.text
    }

    /// A screenshot of the whole screen, with YMUX_SHOTS=1 only. It waits a second first so
    /// animations finish, as a person would see the screen.
    func shot(_ name: String) {
        guard Self.shots else { return }
        sleep(1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    /// Screenshots in dark appearance, with YMUX_SHOTS=1 only; back to light afterwards.
    func inDark(_ body: () -> Void) {
        guard Self.shots else { return }
        XCUIDevice.shared.appearance = .dark
        body()
        XCUIDevice.shared.appearance = .light
    }

    /// Waits until the condition holds; fails the test after the timeout.
    func until(_ timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) {
        wait(for: [expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)], timeout: timeout)
    }

    /// The connection icon, once its label starts with `prefix` ("Connected to ", "Offline").
    func status(_ prefix: String, timeout: TimeInterval = 20) -> XCUIElement? {
        let element = app.descendants(matching: .any).matching(identifier: "status").matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        return element.waitForExistence(timeout: timeout) ? element : nil
    }

    func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    func text(containing value: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", value)).firstMatch
    }

    func goalMenu(_ action: String) -> XCUIElement {
        let menu = app.buttons["goalMore"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        let item = app.buttons[action]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        return item
    }
    func back() { app.navigationBars.buttons.firstMatch.tap() }

    /// Scrolls the list on screen to its top with a tap on the status bar (beside the clock,
    /// away from the Dynamic Island), instead of swiping down over and over.
    func top() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.015)).tap()
    }
}
