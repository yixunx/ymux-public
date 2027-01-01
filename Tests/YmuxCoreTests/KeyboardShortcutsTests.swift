import XCTest
@testable import YmuxCore

/// The shortcuts the user can change (#519): how they're written, saved, matched, searched and kept apart.
final class KeyboardShortcutsTests: XCTestCase {
    private func combo(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> KeyCombo {
        try XCTUnwrap(KeyCombo(text), text, file: file, line: line)
    }

    // MARK: Keys

    func testReadsTheWaysPeopleWriteAShortcut() throws {
        let expected = KeyCombo("k", command: true)
        for text in ["cmd+k", "⌘K", "command k", "CMD + K", "⌘ + k", "k cmd"] { XCTAssertEqual(KeyCombo(text), expected, text) }
        XCTAssertEqual(KeyCombo("⇧⌘J"), KeyCombo("j", command: true, shift: true))
        XCTAssertEqual(KeyCombo("ctrl-tab"), nil)
        XCTAssertEqual(KeyCombo("⌃⇥"), KeyCombo("tab", control: true))
        XCTAssertEqual(KeyCombo("cmd+enter"), KeyCombo("return", command: true))
        XCTAssertEqual(KeyCombo("⌘+"), KeyCombo("+", command: true))
        XCTAssertEqual(KeyCombo("cmd++"), KeyCombo("+", command: true))
        XCTAssertEqual(KeyCombo("cmd+f5"), KeyCombo("f5", command: true))
        for text in ["", "cmd", "⇧⌘", "sidebar", "cmd+k+j"] { XCTAssertNil(KeyCombo(text), text) }
    }

    func testSavedTextReadsBackAndShows() throws {
        for action in ShortcutAction.allCases {
            guard let keys = action.defaultCombo else { continue }
            XCTAssertEqual(KeyCombo(keys.text), keys, action.rawValue)
        }
        XCTAssertEqual(try combo("shift+cmd+j").display, "⇧⌘J")
        XCTAssertEqual(try combo("cmd+opt+ctrl+shift+left").pieces, ["⌃", "⌥", "⇧", "⌘", "←"])
        XCTAssertEqual(try combo("cmd+return").menuKey, "\r")
    }

    func testPressesMatchAndRecord() throws {
        let j = KeyStroke(key: "j", typed: "J", command: true, shift: true)
        XCTAssertTrue(j.matches(try combo("shift+cmd+j")))
        XCTAssertFalse(j.matches(try combo("cmd+j")), "Shift is part of the shortcut")
        XCTAssertEqual(j.combo, try combo("shift+cmd+j"))
        // "?" is ⇧/ on a US keyboard and its own key elsewhere; ⌘+ is typed as ⇧⌘=.
        XCTAssertTrue(KeyStroke(key: "/", typed: "?", shift: true).matches(KeyCombo("?")))
        XCTAssertEqual(KeyStroke(key: "/", typed: "?", shift: true).combo, KeyCombo("?"))
        XCTAssertTrue(KeyStroke(key: "=", typed: "+", command: true, shift: true).matches(try combo("cmd++")))
        XCTAssertEqual(try combo("cmd++").canonical, try combo("shift+cmd+=").canonical)
    }

    // MARK: The catalog

    func testDefaultsHaveNoConflictsAndFollowTheRules() {
        let settings = Settings()
        for action in ShortcutAction.allCases {
            guard let keys = action.defaultCombo else { continue }
            XCTAssertEqual(settings.shortcutConflicts(keys, for: .action(action)), [], action.rawValue)
            if action != .newGoalOptions { XCTAssertNil(action.problem(with: keys), action.rawValue) }
        }
        XCTAssertEqual(settings.shortcutConflicts(GlobalHotkey.default.combo, for: .globalHotkey), [])
        XCTAssertEqual(settings.shortcutClashes(), [:])
        XCTAssertEqual(Set(ShortcutRow.all(settings).map(\.id)).count, ShortcutRow.all(settings).count)
    }

    func testRefusesKeysThatWouldBreakTypingOrMacOS() throws {
        XCTAssertNotNil(ShortcutAction.newGoal.problem(with: KeyCombo("n")), "A plain letter is typed")
        XCTAssertNotNil(ShortcutAction.newGoal.problem(with: KeyCombo("n", option: true)))
        XCTAssertNotNil(ShortcutAction.newGoal.problem(with: KeyCombo("c", control: true)), "Terminals need ⌃C")
        XCTAssertNotNil(ShortcutAction.newGoal.problem(with: try combo("cmd+space")))
        XCTAssertNil(ShortcutAction.newGoal.problem(with: try combo("f5")))
        XCTAssertNil(ShortcutAction.newGoal.problem(with: try combo("ctrl+cmd+n")))
        XCTAssertNil(ShortcutAction.reviewNext.problem(with: KeyCombo("n")), "Review keys work while nothing is typed")
        XCTAssertNotNil(ShortcutAction.reviewNext.problem(with: KeyCombo("escape")))
        XCTAssertNotNil(ShortcutAction.reviewNext.problem(with: KeyCombo("down")), "The page scrolls with it")
    }

    // MARK: Saving

    func testSettingsWithoutShortcutsKeepTheDefaults() throws {
        // As a workspace saved before #519 has them.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as? [String: Any])
        XCTAssertNil(old["keyboardShortcuts"], "Unchanged shortcuts aren't saved")
        old["globalHotkey"] = ["enabled": true, "keyCode": 40, "key": "K", "command": false, "option": false, "control": true, "shift": true]
        let settings = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(settings.combo(.globalHotkey), try combo("ctrl+shift+k"), "The hotkey from #139 stays")
        for action in ShortcutAction.allCases { XCTAssertEqual(settings.combo(.action(action)), action.defaultCombo) }
    }

    func testChangesSurviveSavingAndUnknownOnesAreKept() throws {
        var settings = Settings()
        settings.setShortcut(try combo("ctrl+cmd+j"), for: .nextSidebarItem)
        settings.setShortcut(nil, for: .newGoal)
        settings.setShortcut(KeyCombo("n"), for: .reviewNext)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        XCTAssertEqual(json["keyboardShortcuts"] as? [String: String], ["nextSidebarItem": "ctrl+cmd+j", "newGoal": "", "reviewNext": "n"])
        json["keyboardShortcuts"] = ["nextSidebarItem": "ctrl+cmd+j", "newGoal": "", "fromANewerVersion": "cmd+y", "back": "what is this"]
        let read = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(read.combo(.action(.nextSidebarItem)), try combo("ctrl+cmd+j"))
        XCTAssertNil(read.combo(.action(.newGoal)), "Removed, not back to the default")
        XCTAssertEqual(read.combo(.action(.back)), ShortcutAction.back.defaultCombo, "Unreadable text counts as unchanged")
        let again = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(read)) as? [String: Any])
        XCTAssertEqual((again["keyboardShortcuts"] as? [String: String])?["fromANewerVersion"], "cmd+y")
    }

    func testResetOneAndAll() throws {
        var settings = Settings()
        settings.setShortcut(try combo("cmd+y"), for: .newGoal)
        XCTAssertEqual(settings.shortcuts.customized, [.newGoal])
        settings.setShortcut(ShortcutAction.newGoal.defaultCombo, for: .newGoal)
        XCTAssertNil(settings.keyboardShortcuts, "Back at the default there's nothing to save")

        settings.setShortcut(nil, for: .back)
        var hotkey = GlobalHotkey(enabled: true, keyCode: 40, key: "K", control: true, shift: true)
        settings.setHotkey(hotkey)
        settings.resetShortcuts()
        XCTAssertNil(settings.keyboardShortcuts)
        hotkey = .default; hotkey.enabled = true
        XCTAssertEqual(settings.hotkey, hotkey, "The keys reset; the switch stays on")
    }

    // MARK: Conflicts

    func testSameScopeConflictsAndReplacing() throws {
        var settings = Settings()
        let k = try combo("cmd+k")
        XCTAssertEqual(settings.shortcutConflicts(k, for: .action(.askAside)), [.target(.action(.previousSidebarItem))])
        settings.setShortcut(k, for: .askAside)
        XCTAssertEqual(settings.combo(.action(.askAside)), k)
        XCTAssertNil(settings.combo(.action(.previousSidebarItem)), "Replacing takes them away")
        XCTAssertEqual(settings.shortcutClashes(), [:])
        // The other spelling of the same keys.
        XCTAssertEqual(settings.shortcutConflicts(try combo("shift+cmd+="), for: .action(.back)), [.target(.action(.zoomIn))])
    }

    func testKeysOfOtherSituationsDoNotConflict() throws {
        let settings = Settings()
        // ⌘N and ⌘W each run two actions that are never available together.
        XCTAssertEqual(settings.shortcutConflicts(try combo("cmd+n"), for: .action(.inboxNextGoal)), [])
        XCTAssertEqual(settings.shortcutConflicts(try combo("cmd+w"), for: .action(.closeManagerConversation)), [])
        XCTAssertEqual(settings.shortcutConflicts(try combo("cmd+j"), for: .action(.inboxSnooze)), [], "⌘J moves in the sidebar only outside Inbox")
        // One that works everywhere meets both.
        XCTAssertEqual(settings.shortcutConflicts(try combo("cmd+n"), for: .action(.goTo)), [.target(.action(.inboxNextGoal)), .target(.action(.newGoal))])
    }

    func testFixedShortcutsCanNotBeTaken() throws {
        let settings = Settings()
        XCTAssertEqual(settings.shortcutConflicts(try combo("cmd+c"), for: .action(.newGoal)), [.fixed("Copy")])
        XCTAssertEqual(settings.shortcutConflicts(try combo("cmd+q"), for: .action(.reviewNext)), [.fixed("Quit ymux")])
        XCTAssertEqual(settings.shortcutConflicts(KeyCombo("1"), for: .action(.reviewNext)), [], "A list's digits work only in the list")
    }

    func testTheGlobalHotkeyConflictsOnlyWhileItIsOn() throws {
        var settings = Settings()
        let keys = try combo("ctrl+cmd+s")
        var hotkey = GlobalHotkey(enabled: true, keyCode: 1, key: "S", command: true, control: true)
        XCTAssertEqual(hotkey.combo, keys)
        settings.setHotkey(hotkey)
        XCTAssertNil(settings.combo(.action(.toggleSidebar)), "The hotkey takes its keys from every app, ymux too")
        XCTAssertEqual(settings.shortcutConflicts(keys, for: .action(.toggleSidebar)), [.target(.globalHotkey)])
        settings.setShortcut(keys, for: .toggleSidebar)
        XCTAssertFalse(settings.hotkey.enabled)
        XCTAssertEqual(settings.hotkey.keyCode, 1, "It keeps its keys for when it's turned on again")
        hotkey.enabled = false
        XCTAssertEqual(settings.hotkey, hotkey)
    }

    func testFindsClashesANewDefaultBrings() throws {
        var overrides = ShortcutOverrides()
        overrides.set(.requestUpdate, try combo("cmd+t"))
        var settings = Settings(); settings.shortcuts = overrides
        XCTAssertEqual(settings.shortcutClashes(), [.action(.requestUpdate): [.target(.action(.newManagerConversation))],
                                                    .action(.newManagerConversation): [.target(.action(.requestUpdate))]])
    }

    // MARK: Searching

    private func search(_ text: String, _ settings: Settings = Settings()) -> [String] {
        ShortcutRow.matching(.text(text), in: ShortcutRow.all(settings)).map(\.id)
    }

    func testSearchByNameAndKeyText() throws {
        XCTAssertTrue(search("quick chat").contains("newManagerConversation"))
        XCTAssertTrue(search("sidebar").contains("nextSidebarItem"))
        XCTAssertFalse(search("sidebar").contains("askAside"))
        XCTAssertEqual(search("side chat question"), ["askAside"], "Every word must be there")
        for text in ["⌘K", "cmd+k", "command k"] { XCTAssertEqual(search(text), ["previousSidebarItem"], text) }
        XCTAssertEqual(Set(search("cmd+n")), ["newGoal", "inboxNextGoal"])
        XCTAssertTrue(search("⇧⌘").contains("nextNeedsYou"))
        XCTAssertFalse(search("⇧⌘").contains("newGoal"))
        XCTAssertTrue(search("copy").contains("macOS and editing/Copy"), "Fixed ones are found too")
        XCTAssertEqual(search("nothing like this"), [])
        XCTAssertEqual(search("  ").count, ShortcutRow.all(Settings()).count)
    }

    func testSearchByPressedKeysIsExactAndFollowsChanges() throws {
        var settings = Settings()
        func find(_ text: String) throws -> [String] {
            ShortcutRow.matching(.keys(try combo(text)), in: ShortcutRow.all(settings)).map(\.id)
        }
        XCTAssertEqual(try find("shift+cmd+j"), ["nextNeedsYou"])
        XCTAssertEqual(try find("cmd+w"), ["closeManagerConversation", "closeWindow"])
        XCTAssertEqual(try find("ctrl+shift+y"), ["globalHotkey"], "Found while it's off")
        settings.setShortcut(try combo("shift+cmd+j"), for: .back)
        XCTAssertEqual(try find("shift+cmd+j"), ["back"])
        XCTAssertEqual(try find("ctrl+opt+cmd+z"), [])
        XCTAssertEqual(ShortcutRow.matching(.keys(KeyCombo("?")), in: ShortcutRow.all(settings)).map(\.id), ["reviewKeys"])
    }
}
