import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import YmuxCore
import YmuxMac
@testable import YmuxApp

/// Settings (#519): custom shortcuts reach the menus, key handling and hints at once; recording and
/// searching them; and what the sidebar's search opens.
@MainActor final class ShortcutSettingsTests: XCTestCase {
    private var model: Coordinator!
    private var directory: URL!

    override func setUp() async throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model = try Coordinator(directory: directory)
    }
    override func tearDown() async throws {
        Shortcuts.shared.apply(YmuxCore.Settings())
        GlobalHotkeyController.shared.apply(.default)
        model.flushSaves(); model = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown, repeats: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: code))
    }
    private func set(_ text: String?, for action: ShortcutAction) throws {
        let combo = try text.map { try XCTUnwrap(KeyCombo($0)) }
        Shortcuts.save(to: model) { $0.setShortcut(combo, for: action) }
    }

    // MARK: Menus

    private func withMenu(inbox: Bool = false, _ test: (AppDelegate, [NSMenuItem], WorkspaceWindow) throws -> Void) throws {
        let menu = NSApp.mainMenu, windows = NSApp.windowsMenu, help = NSApp.helpMenu
        defer { NSApp.mainMenu = menu; NSApp.windowsMenu = windows; NSApp.helpMenu = help }
        let app = AppDelegate(); app.model = model
        let workspace = WorkspaceWindow(primary: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; workspace.window = window
        app.installMenu { (window, [workspace]) }
        app.updateInboxMenu?(inbox)
        try test(app, try XCTUnwrap(NSApp.mainMenu).items.compactMap(\.submenu).flatMap(\.items), workspace)
        withExtendedLifetime(app) {}
    }
    private func owners(_ text: String, in items: [NSMenuItem]) throws -> [String] {
        let combo = try XCTUnwrap(KeyCombo(text))
        return items.filter { $0.keyEquivalent == combo.menuKey && $0.keyEquivalentModifierMask == combo.modifierFlags }.map(\.title)
    }

    func testMenuKeysFollowEachChangeAtOnce() throws {
        try withMenu { _, items, _ in
            XCTAssertEqual(try owners("cmd+p", in: items).count, 1)
            let goTo = try XCTUnwrap(items.first { $0.keyEquivalent == "p" && $0.keyEquivalentModifierMask == .command })
            try set("ctrl+cmd+y", for: .goTo)
            XCTAssertEqual(try owners("cmd+p", in: items), [])
            XCTAssertEqual(try owners("ctrl+cmd+y", in: items), [goTo.title])
            // Taking another action's keys leaves that one's item without.
            try set("cmd+k", for: .goTo)
            XCTAssertEqual(try owners("cmd+k", in: items), [goTo.title])
            try set(nil, for: .goTo)
            XCTAssertEqual(goTo.keyEquivalent, "")
            // An action that comes without a shortcut takes one.
            try set("opt+cmd+u", for: .requestUpdate)
            XCTAssertEqual(try owners("opt+cmd+u", in: items).count, 1)
            Shortcuts.save(to: model) { $0.resetShortcuts() }
            XCTAssertEqual(try owners("cmd+p", in: items), [goTo.title])
            XCTAssertEqual(try owners("cmd+k", in: items), ["Previous Sidebar Item"])
            XCTAssertEqual(try owners("opt+cmd+u", in: items), [])
        }
    }

    func testMenuHasNoTwoItemsWithTheSameKeysInAnySituation() throws {
        for inbox in [false, true] {
            try withMenu(inbox: inbox) { app, items, _ in
                func check(_ line: UInt = #line) {
                    let keys = items.filter { !$0.keyEquivalent.isEmpty }.map { "\($0.keyEquivalentModifierMask.rawValue) \($0.keyEquivalent)" }
                    XCTAssertEqual(Set(keys).count, keys.count, "\(Dictionary(grouping: keys) { $0 }.filter { $1.count > 1 }.keys)", line: line)
                }
                check()
                try set("cmd+y", for: .newGoal); check()
                try set("cmd+y", for: .inboxNextGoal); check()
                Shortcuts.save(to: model) { $0.resetShortcuts() }; check()
            }
        }
    }

    func testNewGoalAndNextGoalKeepTheirOwnKeys() throws {
        try withMenu { app, items, _ in
            XCTAssertEqual(try owners("cmd+n", in: items).count, 1)
            let newGoal = try owners("cmd+n", in: items)
            app.updateInboxMenu?(true)
            let next = try owners("cmd+n", in: items)
            XCTAssertEqual(next.count, 1); XCTAssertNotEqual(next, newGoal, "In Inbox ⌘N goes to the next goal")
            XCTAssertEqual(try owners("opt+cmd+n", in: items), newGoal, "and New goal has the Inbox's own shortcut")
            // Each half of the pair moves by itself.
            try set("cmd+y", for: .inboxNextGoal)
            XCTAssertEqual(try owners("cmd+y", in: items), next)
            XCTAssertEqual(try owners("cmd+n", in: items), [])
            app.updateInboxMenu?(false)
            XCTAssertEqual(try owners("cmd+n", in: items), newGoal)
            XCTAssertEqual(try owners("cmd+y", in: items), [], "It's Inbox's key only")
        }
    }

    func testClosingAConversationAndTheWindowKeepTheirOwnKeys() throws {
        model.state.sessions = ["First", "Second"].map { Session(projectID: "meta", title: $0, workspace: directory.path, manager: true) }
        model.projection.applyIfStale()
        try withMenu { _, items, workspace in
            let conversation = try XCTUnwrap(items.first { $0.title == "Close Goal Manager Conversation" })
            workspace.commands.destination = .manager
            conversation.menu?.update()
            XCTAssertEqual(try owners("cmd+w", in: items), [conversation.title])
            try set("ctrl+cmd+w", for: .closeManagerConversation)
            XCTAssertEqual(try owners("ctrl+cmd+w", in: items), [conversation.title])
            XCTAssertEqual(try owners("cmd+w", in: items), ["Close"], "The window's own shortcut doesn't wait for another page")
            workspace.commands.destination = .overview
            conversation.menu?.update()
            XCTAssertEqual(try owners("cmd+w", in: items), ["Close"])
        }
    }

    // MARK: Key handling and hints

    func testCustomMenuShortcutsWinOverTextAndWebViews() throws {
        let y = try key("y", 16, [.command, .control])
        let window = MouseGestureWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        XCTAssertTrue(Shortcuts.prefersMainMenu(try key("j", 38, .command)))
        XCTAssertFalse(Shortcuts.prefersMainMenu(y))
        try set("ctrl+cmd+y", for: .goTo)
        XCTAssertTrue(Shortcuts.prefersMainMenu(y))
        XCTAssertFalse(window.performKeyEquivalent(with: y))
        try set("ctrl+cmd+j", for: .nextSidebarItem)
        XCTAssertFalse(Shortcuts.prefersMainMenu(try key("j", 38, .command)), "The old key goes to the focused view again")
        XCTAssertFalse(Shortcuts.prefersMainMenu(try key("y", 16)), "Typing never does")
    }

    func testHintsNameTheKeysInUse() throws {
        XCTAssertEqual(Shortcuts.help("New goal", .newGoal), "New goal (⌘N)")
        XCTAssertTrue(InboxLabels.exitHelp("collapses this").contains("⇧⌘I or Esc"))
        try set("cmd+y", for: .newGoal)
        XCTAssertEqual(Shortcuts.help("New goal", .newGoal), "New goal (⌘Y)")
        try set(nil, for: .newGoal)
        XCTAssertEqual(Shortcuts.help("New goal", .newGoal), "New goal")
        try set(nil, for: .inboxToggle)
        XCTAssertTrue(InboxLabels.exitHelp("collapses this").hasPrefix("Back to the sidebar (Esc)."))
        XCTAssertNil(Shortcuts.button(.newGoal))
        XCTAssertEqual(Shortcuts.button(.send)?.key, .return)
    }

    func testReviewTakesCustomSingleKeys() throws {
        XCTAssertEqual(Shortcuts.review(try key("]", 30)), .reviewNext)
        XCTAssertEqual(Shortcuts.review(try key("C", 8, .shift)), .reviewComment)
        try set("n", for: .reviewNext)
        try set("cmd+y", for: .reviewSideBySide)
        try set(nil, for: .reviewViewed)
        XCTAssertNil(Shortcuts.review(try key("]", 30)))
        XCTAssertNil(Shortcuts.review(try key("v", 9)))

        let page = ReviewWKWebView(frame: .zero)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = page
        defer { window.contentView = nil }
        XCTAssertTrue(window.makeFirstResponder(page))
        var pressed: [ShortcutAction?] = []
        page.onKey = { pressed.append($0) }
        page.keyDown(with: try key("n", 45))
        page.keyDown(with: try key("]", 30))
        XCTAssertTrue(page.performKeyEquivalent(with: try key("y", 16, .command)))
        XCTAssertEqual(pressed, [.reviewNext, .reviewSideBySide])
        XCTAssertTrue(ReviewShortcuts.list.contains { $0.keys == "N · [" })
        XCTAssertFalse(ReviewShortcuts.list.contains { $0.text.hasPrefix("Mark the step viewed") }, "No keys, no line")
    }

    func testSavedShortcutsApplyAfterRelaunch() throws {
        try set("ctrl+cmd+y", for: .goTo)
        model.flushSaves(); model = nil
        Shortcuts.shared.apply(YmuxCore.Settings())
        model = try Coordinator(directory: directory)
        Shortcuts.shared.apply(model.state.settings)
        XCTAssertEqual(Shortcuts.keys(.goTo), "⌃⌘Y")
    }

    // MARK: Recording and capturing

    func testRecordingAssignsCancelsAndClears() throws {
        let recorder = ShortcutRecorder(model: model)
        defer { recorder.stop() }
        recorder.record(.action(.newGoal))
        XCTAssertTrue(recorder.handle(try key("n", 45)), "Swallowed, so a typed letter does nothing else")
        XCTAssertNotNil(recorder.problem); XCTAssertEqual(recorder.target, .action(.newGoal), "Still waiting for a usable one")
        XCTAssertTrue(recorder.handle(try key("y", 16, .command)))
        XCTAssertNil(recorder.target); XCTAssertNil(recorder.problem)
        XCTAssertEqual(Shortcuts.keys(.newGoal), "⌘Y")

        recorder.record(.action(.newGoal))
        XCTAssertTrue(recorder.handle(try key("\u{1b}", 53)))
        XCTAssertNil(recorder.target); XCTAssertEqual(Shortcuts.keys(.newGoal), "⌘Y")

        recorder.record(.action(.newGoal))
        XCTAssertTrue(recorder.handle(try key("\u{7f}", 51)))
        XCTAssertNil(Shortcuts.combo(.newGoal))
        XCTAssertFalse(recorder.handle(try key("y", 16)), "Not recording: keys go on")

        XCTAssertTrue(model.state.settings.shortcuts.isCustomized(.newGoal), "Saved with the workspace")
        recorder.reset(.action(.newGoal))
        XCTAssertEqual(Shortcuts.keys(.newGoal), "⌘N")
    }

    func testAConflictWaitsForReplaceOrCancel() throws {
        let recorder = ShortcutRecorder(model: model)
        defer { recorder.stop() }
        let k = try key("k", 40, .command)
        recorder.record(.action(.askAside)); XCTAssertTrue(recorder.handle(k))
        XCTAssertEqual(recorder.pending?.conflicts, [.target(.action(.previousSidebarItem))])
        XCTAssertEqual(Shortcuts.keys(.askAside), "⌥⌘K", "Nothing changes yet")
        XCTAssertTrue(recorder.handle(try key("\u{1b}", 53)))
        XCTAssertNil(recorder.pending); XCTAssertEqual(Shortcuts.keys(.previousSidebarItem), "⌘K")

        recorder.record(.action(.askAside)); _ = recorder.handle(k)
        recorder.replace()
        XCTAssertEqual(Shortcuts.keys(.askAside), "⌘K")
        XCTAssertNil(Shortcuts.keys(.previousSidebarItem))
        // Resetting the one that lost its keys meets the one that has them now.
        recorder.reset(.action(.previousSidebarItem))
        XCTAssertEqual(recorder.pending?.conflicts, [.target(.action(.askAside))])
        recorder.replace()
        XCTAssertEqual(Shortcuts.keys(.previousSidebarItem), "⌘K"); XCTAssertNil(Shortcuts.keys(.askAside))
        recorder.resetAll()
        XCTAssertEqual(Shortcuts.keys(.askAside), "⌥⌘K")

        recorder.record(.action(.askAside)); _ = recorder.handle(try key("c", 8, .command))
        XCTAssertEqual(recorder.pending?.fixed, "Copy")
        recorder.replace()
        XCTAssertEqual(Shortcuts.keys(.askAside), "⌥⌘K", "Copy can't be replaced")
    }

    func testRecordsTheGlobalHotkey() throws {
        let recorder = ShortcutRecorder(model: model)
        defer { recorder.stop() }
        recorder.record(.globalHotkey)
        XCTAssertTrue(GlobalHotkeyController.shared.recording, "The old hotkey must not fire")
        XCTAssertTrue(recorder.handle(try key("k", 40, .command)))
        XCTAssertNotNil(recorder.problem, "⌘ alone would take other apps' shortcuts")
        XCTAssertTrue(recorder.handle(try key("k", 40, [.control, .shift, .option])))
        XCTAssertFalse(GlobalHotkeyController.shared.recording)
        XCTAssertEqual(model.state.settings.globalHotkey, GlobalHotkey(enabled: true, keyCode: 40, key: "K", option: true, control: true, shift: true))
        recorder.record(.globalHotkey); _ = recorder.handle(try key("\u{7f}", 51))
        XCTAssertFalse(model.state.settings.hotkey.enabled)
    }

    func testCaptureModeSearchesByPressedKeys() throws {
        let recorder = ShortcutRecorder(model: model)
        defer { recorder.stop() }
        recorder.text = "sidebar"
        recorder.toggleCapture()
        XCTAssertTrue(recorder.query.isEmpty)
        XCTAssertTrue(recorder.handle(try key("j", 38, [.command, .shift])))
        XCTAssertEqual(recorder.query, .keys(try XCTUnwrap(KeyCombo("⇧⌘J"))))
        XCTAssertTrue(recorder.handle(try key("w", 13, .command)), "Searched for, not run")
        XCTAssertEqual(recorder.captured?.display, "⌘W")
        recorder.clearSearch()
        XCTAssertTrue(recorder.capturing); XCTAssertTrue(recorder.query.isEmpty)
        _ = recorder.handle(try key("\u{1b}", 53))
        XCTAssertEqual(recorder.captured?.display, "Esc", "Esc can be searched for")
        _ = recorder.handle(try key("\u{1b}", 53))
        XCTAssertFalse(recorder.capturing)
        XCTAssertFalse(recorder.handle(try key("j", 38, [.command, .shift])))
    }

    func testClosingSettingsWhileRecordingGivesTheHotkeyBack() throws {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let recorder = ShortcutRecorder(model: model)
        window.contentView = NSHostingView(rootView: ShortcutSettings(model: model, selection: SettingsSelection(), recorder: recorder))
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(recorder.window === window)
        recorder.record(.globalHotkey)
        XCTAssertTrue(GlobalHotkeyController.shared.recording)
        window.contentView = nil
        XCTAssertFalse(GlobalHotkeyController.shared.recording)
    }

    // MARK: Settings search and layout

    private func pages(_ text: String) -> [String] {
        SettingsSearch.results(text, settings: YmuxCore.Settings(), pages: Array(SettingsPage.groups([phone]).joined())).map { $0.page.title + "/" + $0.title }
    }
    private var phone: SettingsPane {
        SettingsPane(id: "phone", title: "Phone", systemImage: "iphone", keywords: "iphone", entries: [SettingsEntry("Allow phone connections", "tailscale")]) { AnyView(EmptyView()) }
    }

    func testSearchOpensAgentInterfaceOnASupportedProvider() throws {
        let selection = SettingsSelection()
        for (query, current, expected) in [("chat ui", AgentProvider.agy, AgentProvider.codex), ("terminal", .claude, .claude), ("panel", .pi, .pi)] {
            selection.modelProvider = current
            let results = SettingsSearch.results(query, settings: YmuxCore.Settings())
            let hit = try XCTUnwrap(results.first { $0.page.tab == .models && $0.anchor == "agentInterface" }, query)
            selection.open(hit.page.tab, anchor: hit.anchor)
            XCTAssertEqual(selection.tab, .models)
            XCTAssertEqual(selection.modelProvider, expected)
        }
    }

    func testFocusSearchOpensAppearanceIncludingTheOldName() throws {
        for query in ["highlight", "focused pane", "Highlight the focused pane", "highlight focused pane", "header tint", "outline", "off", "keyboard focus"] {
            let results = SettingsSearch.results(query, settings: YmuxCore.Settings())
            let hit = try XCTUnwrap(results.first { $0.title == "Focused pane" }, query)
            XCTAssertEqual(hit.page.tab, .appearance)
            XCTAssertEqual(hit.anchor, "focus")
            if query == "highlight" || query == "focused pane" {
                XCTAssertEqual(results.first?.id, hit.id)
                // “highlight” also matches actions like “Expand the highlighted gap”.
                XCTAssertFalse(results.contains { $0.page.tab == .shortcuts && $0.shortcuts == nil })
                let selection = SettingsSelection()
                selection.open(hit.page.tab, anchor: hit.anchor, shortcuts: hit.shortcuts)
                XCTAssertEqual(selection.tab, .appearance)
                XCTAssertEqual(selection.jump?.anchor, "focus")
                XCTAssertNil(selection.shortcutSearch)
            }
        }
    }

    func testSidebarSearchFindsPagesAndSettings() throws {
        XCTAssertEqual(pages("dictation").first, "Dictation/Dictation")
        XCTAssertTrue(pages("hibernate").contains("Advanced/Hibernate idle agents"))
        XCTAssertTrue(pages("auto-approve").contains("Advanced/Auto-approve Antigravity tool calls"))
        XCTAssertTrue(pages("unsandboxed").contains("Advanced/Auto-approve Antigravity tool calls"))
        XCTAssertTrue(pages("approval rules").contains("Advanced/Antigravity approval rules"))
        XCTAssertEqual(pages("theme").prefix(2), ["Appearance/Theme", "Appearance/Theme files"])
        XCTAssertTrue(pages("font").contains("Appearance/Discussion font size"))
        XCTAssertTrue(pages("shortcut").contains("Keyboard Shortcuts/Keyboard Shortcuts"))
        XCTAssertEqual(pages("tailscale"), ["Phone/Allow phone connections"])
        XCTAssertTrue(pages("ymuxd").allSatisfy { $0.hasPrefix("Remote Hosts/") }); XCTAssertFalse(pages("ymuxd").isEmpty)
        XCTAssertEqual(pages("zzz"), []); XCTAssertEqual(pages("  "), [])
        XCTAssertFalse(SettingsSearch.results("tailscale", settings: YmuxCore.Settings(), pages: Array(SettingsPage.groups([]).joined())).contains { $0.page.title == "Phone" },
                       "A build without phone access has no page to open")
    }

    func testSearchResultsOpenTheirPage() throws {
        let selection = SettingsSelection()
        let hibernate = try XCTUnwrap(SettingsSearch.results("hibernate", settings: YmuxCore.Settings()).first)
        selection.open(hibernate.page.tab, anchor: hibernate.anchor, shortcuts: hibernate.shortcuts)
        XCTAssertEqual(selection.tab, .advanced); XCTAssertEqual(selection.jump?.anchor, "memory"); XCTAssertNil(selection.shortcutSearch)
        let agyAuto = try XCTUnwrap(SettingsSearch.results("auto approve agy", settings: YmuxCore.Settings()).first)
        XCTAssertEqual(agyAuto.title, "Auto-approve Antigravity tool calls")
        selection.open(agyAuto.page.tab, anchor: agyAuto.anchor, shortcuts: agyAuto.shortcuts)
        XCTAssertEqual(selection.tab, .advanced); XCTAssertEqual(selection.jump?.anchor, "agyApprovalRules")
        let agyRules = try XCTUnwrap(SettingsSearch.results("Antigravity approval rules", settings: YmuxCore.Settings()).first)
        XCTAssertEqual(agyRules.anchor, "agyApprovalRules")
        let first = selection.jump
        selection.open(.advanced, anchor: "memory")
        XCTAssertNotEqual(selection.jump, first, "Clicking the result again scrolls again")
        let keys = try XCTUnwrap(SettingsSearch.results("⌘K", settings: YmuxCore.Settings()).first)
        XCTAssertEqual(keys.title, "1 shortcut for “⌘K”")
        selection.open(keys.page.tab, anchor: keys.anchor, shortcuts: keys.shortcuts)
        XCTAssertEqual(selection.tab, .shortcuts); XCTAssertEqual(selection.shortcutSearch, "⌘K")
    }

    func testPagesAreGroupedAsDecided() {
        XCTAssertEqual(SettingsPage.groups([phone]).map { $0.map(\.title) },
                       [["General", "Appearance", "Keyboard Shortcuts", "Notifications", "Dictation"], ["Models", "Phone", "Remote Hosts"], ["Advanced"]])
        XCTAssertEqual(SettingsPage.groups([])[1].map(\.title), ["Models", "Remote Hosts"])
    }

    func testRemoteWorkSurvivesOtherPagesAndClosing() {
        let selection = SettingsSelection()
        let work = selection.work(on: "a")
        work.install.running = true
        selection.open(.general); selection.open(.remoteHosts)
        XCTAssertTrue(selection.work(on: "a") === work)
        _ = selection.work(on: "b")
        selection.closed()
        XCTAssertTrue(selection.work(on: "a") === work, "An install under way keeps its log")
        work.install.running = false
        selection.closed()
        XCTAssertFalse(selection.work(on: "a") === work)
    }

    func testToolPathStatusAndModelFilterAndThemeColumns() throws {
        let file = directory.appendingPathComponent("tool with space")
        XCTAssertEqual(ToolPathStatus(file.path), .missing)
        try Data("#!/bin/sh".utf8).write(to: file)
        XCTAssertEqual(ToolPathStatus(file.path), .notExecutable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        XCTAssertEqual(ToolPathStatus("  \(file.path)\n"), .found, "Whitespace around a pasted path is trimmed (#240)")
        XCTAssertEqual(ToolPathStatus(directory.path), .notExecutable)

        let rows = [("openai/gpt", ["low", "high"]), ("google/gemini", ["high"])].map { name, efforts in
            ModelSettingsRow(capability: ModelCapability(provider: .pi, model: name, name: name, efforts: efforts, defaultEffort: efforts[0], isDefault: false), hostID: nil, hostName: nil)
        }
        XCTAssertEqual(ModelSettings.filtered(rows, by: "GPT").map(\.capability.model), ["openai/gpt"])
        XCTAssertEqual(ModelSettings.filtered(rows, by: "high").count, 2)
        XCTAssertEqual(ModelSettings.filtered(rows, by: "gemini low"), [])
        XCTAssertEqual(ModelSettings.filtered(rows, by: " ").count, 2)

        XCTAssertEqual([200, 340, 515, 700, 900].map { ThemeGalleryView.columns(fitting: $0) }, [2, 2, 3, 4, 5])
    }
}
