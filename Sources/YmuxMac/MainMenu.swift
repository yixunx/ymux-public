import AppKit

/// The menu bar. AppKit offers it every key press, typed letters too, and before it looks for an
/// item with that key it asks every item whether it's enabled: about 1 ms a key with ymux's
/// menus, a sixth of a typed letter's work. A key pressed without ⌘, ⌃, ⌥ or fn can only match
/// an item whose key needs none of them; when there's no such item it isn't looked for, and the
/// key goes on to the window as it did when no item matched.
public final class MainMenu: NSMenu {
    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, Self.isPlain(event), !Self.hasPlainKey(self) { return false }
        return super.performKeyEquivalent(with: event)
    }

    /// Pressed with Shift or Caps Lock at most.
    static func isPlain(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).isSubset(of: [.shift, .capsLock])
    }

    /// Whether an item, in any submenu, has a key that needs none of ⌘, ⌃, ⌥ and fn.
    static func hasPlainKey(_ menu: NSMenu) -> Bool {
        menu.items.contains { item in
            // A function key (F5) needs no modifier in the menu, but its press has the fn flag.
            if item.keyEquivalentModifierMask.isDisjoint(with: [.command, .control, .option, .function]),
               let key = item.keyEquivalent.unicodeScalars.first, !(0xF700...0xF8FF).contains(key.value) { return true }
            return item.submenu.map(hasPlainKey) ?? false
        }
    }
}
