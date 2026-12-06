import XCTest
@testable import YmuxCore

/// A dictation app's ⌘V (#428): which pastes are dictation, what each focus does, and the settings.
final class DictationPasteTests: XCTestCase {
    func testEachFocusGivesTheIssuesOutcome() {
        let cases: [(DictationPaste.Focus, Bool, Bool, DictationPaste.Outcome)] = [
            (.replyBox, true, true, .pasteThenSend),
            (.replyBox, true, false, .pasteAsUsual),
            (.noTextInput, true, true, .sendDirectly),
            (.noTextInput, true, false, .insertInReplyBox),
            (.noTextInput, false, true, .pasteAsUsual),
            (.noTextInput, false, false, .pasteAsUsual),
            (.otherTextInput, true, true, .pasteAsUsual),
            (.otherTextInput, false, true, .pasteAsUsual),
            (.otherTextInput, true, false, .pasteAsUsual),
        ]
        for (focus, hasBox, sends, expected) in cases {
            XCTAssertEqual(DictationPaste.outcome(focus: focus, pageHasReplyBox: hasBox, sends: sends), expected)
        }
    }

    func testDirectDictationUsesTheOpeningRequestOnlyWithAnEmptyDraft() {
        let requests = ["First", "Second"]
        XCTAssertEqual(DictationPaste.replyAction(draftIsEmpty: true, current: nil, requests: requests), "First")
        XCTAssertEqual(DictationPaste.replyAction(draftIsEmpty: true, current: "Second", requests: requests), "Second")
        XCTAssertEqual(DictationPaste.replyAction(draftIsEmpty: true, current: "Closed", requests: requests), "First")
        XCTAssertNil(DictationPaste.replyAction(draftIsEmpty: true, current: "Closed", requests: []))
        XCTAssertNil(DictationPaste.replyAction(draftIsEmpty: false, current: "Second", requests: requests))
    }

    func testOnlyAListedAppsPasteIsDictation() {
        let apps = DictationPaste.defaultApps
        XCTAssertTrue(DictationPaste.isDictationApp(sourcePID: 4242, ownPID: 100, bundleID: "com.pais.handy", apps: apps))
        XCTAssertTrue(DictationPaste.isDictationApp(sourcePID: 4242, ownPID: 100, bundleID: "com.Pais.Handy", apps: apps), "bundle IDs compare without case")
        XCTAssertFalse(DictationPaste.isDictationApp(sourcePID: 0, ownPID: 100, bundleID: "com.pais.handy", apps: apps), "the hardware keyboard's events have PID 0")
        XCTAssertFalse(DictationPaste.isDictationApp(sourcePID: 100, ownPID: 100, bundleID: "com.pais.handy", apps: apps), "ymux's own events")
        XCTAssertFalse(DictationPaste.isDictationApp(sourcePID: 4242, ownPID: 100, bundleID: "com.example.other", apps: apps))
        XCTAssertFalse(DictationPaste.isDictationApp(sourcePID: 4242, ownPID: 100, bundleID: nil, apps: apps), "a process without a bundle ID")
        XCTAssertFalse(DictationPaste.isDictationApp(sourcePID: 4242, ownPID: 100, bundleID: "com.pais.handy", apps: []), "an empty list turns it off")
    }

    func testOnlyCommandVAloneIsAPaste() {
        XCTAssertTrue(DictationPaste.isPaste(keyCode: 9, character: "v", command: true, shift: false, option: false, control: false))
        // Another layout puts V elsewhere; its character still says V.
        XCTAssertTrue(DictationPaste.isPaste(keyCode: 47, character: "v", command: true, shift: false, option: false, control: false))
        XCTAssertFalse(DictationPaste.isPaste(keyCode: 9, character: "v", command: false, shift: false, option: false, control: false), "plain V")
        XCTAssertFalse(DictationPaste.isPaste(keyCode: 9, character: "V", command: true, shift: true, option: false, control: false), "⇧⌘V")
        XCTAssertFalse(DictationPaste.isPaste(keyCode: 9, character: "v", command: true, shift: false, option: true, control: false), "⌥⌘V")
        XCTAssertFalse(DictationPaste.isPaste(keyCode: 9, character: "v", command: true, shift: false, option: false, control: true), "⌃⌘V")
        XCTAssertFalse(DictationPaste.isPaste(keyCode: 15, character: "r", command: true, shift: false, option: false, control: false), "⌘R")
    }

    func testTypedBundleIDsAreCleanedAndNotRepeated() {
        XCTAssertEqual(DictationPaste.cleaned("  com.pais.handy\n"), "com.pais.handy")
        XCTAssertEqual(DictationPaste.cleaned("com.super-whisper.app_2"), "com.super-whisper.app_2")
        for bad in ["", "handy", "com..handy", ".com.handy", "com.handy.", "com.pais handy", "com/pais/handy", "com.päis.handy"] {
            XCTAssertNil(DictationPaste.cleaned(bad), bad)
        }
        let apps = ["com.pais.handy"]
        XCTAssertEqual(DictationPaste.adding(" com.example.dictate ", to: apps), ["com.pais.handy", "com.example.dictate"])
        XCTAssertEqual(DictationPaste.adding("COM.PAIS.HANDY", to: apps), apps, "already listed")
        XCTAssertEqual(DictationPaste.adding("not a bundle id", to: apps), apps)
    }

    func testDictationSettingsDefaultOnWithHandyAndSurviveEncoding() throws {
        // Settings saved before #428 have neither value.
        var old = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(Settings()))
        XCTAssertNil(old.sendDictatedText); XCTAssertNil(old.dictationApps)
        XCTAssertTrue(old.sendsDictatedText)
        XCTAssertEqual(old.dictationAppIDs, ["com.pais.handy"])
        old.dictationApps = []
        XCTAssertEqual(old.dictationAppIDs, [], "an emptied list stays empty")

        var settings = Settings()
        settings.sendDictatedText = false
        settings.dictationApps = ["com.pais.handy", "com.example.dictate"]
        let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(decoded.sendsDictatedText)
        XCTAssertEqual(decoded.dictationAppIDs, ["com.pais.handy", "com.example.dictate"])
    }

    @MainActor func testDictationSettingsSurviveACoordinatorRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-dictation-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var c: Coordinator! = try Coordinator(directory: root)
        XCTAssertTrue(c.state.settings.sendsDictatedText)
        XCTAssertEqual(c.state.settings.dictationAppIDs, DictationPaste.defaultApps)
        c.state.settings.sendDictatedText = false
        c.state.settings.dictationApps = DictationPaste.adding("com.example.dictate", to: c.state.settings.dictationAppIDs)
        c.saveUI()
        c.flushSaves()
        c = nil

        let reopened = try Coordinator(directory: root)
        XCTAssertFalse(reopened.state.settings.sendsDictatedText)
        XCTAssertEqual(reopened.state.settings.dictationAppIDs, ["com.pais.handy", "com.example.dictate"])
    }
}
