import XCTest
@testable import YmuxApp

final class PaneHighlightTests: XCTestCase {
    @MainActor func testHighlightIsOptInAndPersistsAcrossWindows() throws {
        let suite = "PaneHighlightTests.\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let preference = PaneHighlight(store: store)
        XCTAssertFalse(preference.enabled)
        XCTAssertFalse(preference.shows(focused: true))
        XCTAssertFalse(preference.shows(focused: false))

        preference.enabled = true
        let reopened = PaneHighlight(store: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertTrue(reopened.enabled)
        XCTAssertTrue(reopened.shows(focused: true))
        XCTAssertFalse(reopened.shows(focused: false))

        reopened.enabled = false
        XCTAssertFalse(PaneHighlight(store: store).enabled)
    }
}
