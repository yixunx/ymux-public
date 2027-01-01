import XCTest
import YmuxCore
@testable import YmuxApp

@MainActor final class PaneHighlightTests: XCTestCase {
    func testDefaultsMigrationAndPersistenceAcrossWindows() throws {
        let suite = "PaneHighlightTests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        XCTAssertEqual(PaneHighlight(store: store).mode, .headerTint)
        store.set(false, forKey: "highlightFocusedPane")
        XCTAssertEqual(PaneHighlight(store: store).mode, .headerTint)
        store.set(true, forKey: "highlightFocusedPane")
        let preference = PaneHighlight(store: store)
        XCTAssertEqual(preference.mode, .outline)
        store.removeObject(forKey: "highlightFocusedPane")
        XCTAssertEqual(PaneHighlight(store: store).mode, .outline)

        for mode in PaneHighlight.Mode.allCases {
            preference.mode = mode
            XCTAssertEqual(store.bool(forKey: "highlightFocusedPane"), mode == .outline)
            let reopened = PaneHighlight(store: try XCTUnwrap(UserDefaults(suiteName: suite)))
            XCTAssertEqual(reopened.mode, mode)
        }
        store.set(true, forKey: "highlightFocusedPane")
        XCTAssertEqual(PaneHighlight(store: store).mode, .off, "A saved choice takes priority over the old switch")
    }

    func testExactlyOneTintInKeyWindowIncludingNestedReplies() throws {
        let suite = "PaneHighlightTests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let preference = PaneHighlight(store: store)
        for mode in PaneHighlight.Mode.allCases {
            preference.mode = mode
            XCTAssertEqual(preference.showsOutline(focused: true), mode == .outline)
            XCTAssertFalse(preference.showsOutline(focused: false))
            for region in FocusRegion.allCases {
                for inside in [false, true] {
                    let focus = WorkspaceFocus(region, insideAgent: inside)
                    let expected: WorkspacePane = region == .sidebar ? .sidebar :
                        (region == .agent || (region == .reply && inside) ? .agent : .main)
                    for pane: WorkspacePane in [.sidebar, .main, .agent] {
                        XCTAssertEqual(preference.tints(pane, focus: focus), mode == .headerTint && pane == expected)
                        XCTAssertFalse(preference.tints(pane, focus: nil))
                    }
                }
            }
        }
    }

    func testComposerBorderUsesPanelInkUnlessOutlined() throws {
        let suite = "PaneHighlightTests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let preference = PaneHighlight(store: store)
        let theme = WorkspaceTheme.resolve("monokai").agentPanelTheme()
        for mode in PaneHighlight.Mode.allCases {
            preference.mode = mode
            let passive = preference.chatBorder(focused: false, theme: theme)
            XCTAssertEqual(passive.width, 1)
            XCTAssertEqual(passive.color, theme.borderColor)
            let active = preference.chatBorder(focused: true, theme: theme)
            XCTAssertEqual(active.width, mode == .outline ? 2 : 1)
            XCTAssertEqual(active.color, mode == .outline ? theme.focusColor.opacity(0.85) : theme.secondaryTextColor)
        }
    }
}
