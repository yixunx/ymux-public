import AppKit
import XCTest
@testable import YmuxCanvas

final class TerminalKeyRoutingTests: XCTestCase {
    private func key(_ characters: String, _ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 36, type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
    }

    func testControlReturnIsClaimedBeforeTheContextMenuEquivalent() {
        XCTAssertTrue(TerminalKeyRouting.claimsKeyEquivalent(key("\r", .control)))
        XCTAssertTrue(TerminalKeyRouting.claimsKeyEquivalent(key("\r", [.control, .shift])))
        XCTAssertTrue(TerminalKeyRouting.claimsKeyEquivalent(key("\r", [.control, .option])))
    }

    func testOtherKeysKeepNormalRouting() {
        XCTAssertFalse(TerminalKeyRouting.claimsKeyEquivalent(key("\r", [])))
        XCTAssertFalse(TerminalKeyRouting.claimsKeyEquivalent(key("\r", .shift)))
        XCTAssertFalse(TerminalKeyRouting.claimsKeyEquivalent(key("\r", [.control, .command])))
        XCTAssertFalse(TerminalKeyRouting.claimsKeyEquivalent(key("c", .control, keyCode: 8)))
        XCTAssertFalse(TerminalKeyRouting.claimsKeyEquivalent(key("\r", .control, type: .keyUp)))
    }
}
