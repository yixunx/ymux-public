#if os(macOS)
import XCTest
import AppKit
@testable import YmuxMac

/// The menu bar skips its search for typed keys, which no item's key can match, so typing
/// doesn't ask every item whether it's enabled; keys with ⌘, ⌃, ⌥ or fn are looked for as before.
@MainActor final class MainMenuTests: XCTestCase {
    private final class Target: NSObject, NSMenuItemValidation {
        var validations = 0, fired: [String] = []
        @objc func act(_ sender: NSMenuItem) { fired.append(sender.title) }
        func validateMenuItem(_ item: NSMenuItem) -> Bool { validations += 1; return true }
    }

    private func menu(_ target: Target) -> MainMenu {
        _ = NSApplication.shared
        let main = MainMenu(), top = NSMenuItem(title: "Go", action: nil, keyEquivalent: ""), go = NSMenu(title: "Go")
        for (title, key, mask) in [("Go To", "k", NSEvent.ModifierFlags.command), ("Inbox", "i", [.command, .shift]), ("Options", "\t", .control), ("Zoom", "=", .option)] {
            let item = go.addItem(withTitle: title, action: #selector(Target.act(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = mask; item.target = target
        }
        for i in 0..<10 { go.addItem(withTitle: "Item \(i)", action: #selector(Target.act(_:)), keyEquivalent: "").target = target }
        top.submenu = go; main.addItem(top)
        return main
    }

    private func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code)!
    }

    func testTypedKeysSkipTheSearch() {
        let target = Target(), main = menu(target)
        for event in [key("a", 0), key("k", 40), key("A", 0, .shift), key("I", 34, .shift), key("\t", 48), key("\r", 36), key("\u{1b}", 53), key("b", 11, .capsLock)] {
            XCTAssertFalse(main.performKeyEquivalent(with: event), event.characters ?? "")
        }
        XCTAssertEqual(target.validations, 0)
        XCTAssertEqual(target.fired, [])
    }

    func testKeysWithModifiersAreLookedFor() {
        let target = Target(), main = menu(target)
        XCTAssertTrue(main.performKeyEquivalent(with: key("k", 40, .command)))
        XCTAssertTrue(main.performKeyEquivalent(with: key("i", 34, [.command, .shift])))
        XCTAssertTrue(main.performKeyEquivalent(with: key("\t", 48, .control)))
        XCTAssertTrue(main.performKeyEquivalent(with: key("=", 24, .option)))
        XCTAssertFalse(main.performKeyEquivalent(with: key("j", 38, .command)))
        XCTAssertEqual(target.fired, ["Go To", "Inbox", "Options", "Zoom"])
        XCTAssertGreaterThan(target.validations, 0)
    }

    /// Once some item's key needs no modifier, typed keys are looked for again, so it still works.
    func testAnItemWithAPlainKeyIsStillFound() {
        let target = Target(), main = menu(target)
        let plain = main.items[0].submenu!.addItem(withTitle: "Next", action: #selector(Target.act(_:)), keyEquivalent: "n")
        plain.keyEquivalentModifierMask = []; plain.target = target
        XCTAssertTrue(main.performKeyEquivalent(with: key("n", 45)))
        XCTAssertFalse(main.performKeyEquivalent(with: key("a", 0)))
        XCTAssertEqual(target.fired, ["Next"])
        XCTAssertGreaterThan(target.validations, 0)
    }
}
#endif
