import XCTest
@testable import YmuxCore

final class GlobalHotkeyTests: XCTestCase {
    func testDefaultIsOffAndUsable() {
        let key = Settings().hotkey
        XCTAssertFalse(key.enabled)
        XCTAssertEqual(key.display, "⌃⇧Y")
        XCTAssertNil(key.problem)
    }

    func testDisplayAndCarbonModifiersFollowTheKeys() {
        let key = GlobalHotkey(keyCode: 46, key: "M", command: true, option: true, control: true, shift: true)
        XCTAssertEqual(key.display, "⌃⌥⇧⌘M")
        XCTAssertEqual(key.carbonModifiers, 0x100 | 0x200 | 0x800 | 0x1000)
    }

    func testRefusesCombinationsThatTakeOtherAppsKeys() {
        XCTAssertNotNil(GlobalHotkey(keyCode: 8, key: "C", command: true).problem, "⌘C belongs to every app")
        XCTAssertNotNil(GlobalHotkey(keyCode: 14, key: "E", option: true).problem, "⌥E types a character")
        XCTAssertNotNil(GlobalHotkey(keyCode: 14, key: "E", option: true, shift: true).problem)
        XCTAssertNotNil(GlobalHotkey(keyCode: 48, key: "⇥", control: true).problem, "⌃Tab is New Goal Options")
        XCTAssertNotNil(GlobalHotkey(keyCode: 49, key: "Space", control: true).problem, "⌃Space switches input sources")
        XCTAssertNotNil(GlobalHotkey(keyCode: 59, key: "⌃", control: true).problem, "a modifier alone isn't a key")
        XCTAssertNil(GlobalHotkey(keyCode: 16, key: "Y", command: true, option: true).problem)
        XCTAssertNil(GlobalHotkey(keyCode: 48, key: "⇥", option: true, control: true).problem)
    }

    func testSettingsKeepTheHotkey() throws {
        var settings = Settings()
        settings.globalHotkey = GlobalHotkey(keyCode: 46, key: "M", option: true, control: true)
        let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.hotkey, settings.globalHotkey)
        // Stores written before #139 have no hotkey and get the default.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as! [String: Any]
        old.removeValue(forKey: "globalHotkey")
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: old)).hotkey, .default)
    }

    func testKeyNames() {
        XCTAssertEqual(GlobalHotkey.keyName(keyCode: 16, characters: "y"), "Y")
        XCTAssertEqual(GlobalHotkey.keyName(keyCode: 122, characters: "\u{F704}"), "F1")
        XCTAssertEqual(GlobalHotkey.keyName(keyCode: 49, characters: " "), "Space")
    }
}
