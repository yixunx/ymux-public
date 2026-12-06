import XCTest
@testable import YmuxCore

final class TextSizeTests: XCTestCase {
    func testMissingPreferencesUseLargerDefaultsAndValuesAreBounded() throws {
        let old = try JSONEncoder().encode(Settings())
        let settings = try JSONDecoder().decode(Settings.self, from: old)
        XCTAssertEqual(settings.discussionTextSize, 15)
        XCTAssertEqual(settings.terminalTextSize, 14)
        XCTAssertEqual(settings.discussionWidth, 860)
        var changed = settings
        changed.discussionMaxWidth = 5000
        XCTAssertEqual(changed.discussionWidth, 1600)
        changed.discussionMaxWidth = 0
        XCTAssertEqual(changed.discussionWidth, 480)
        changed.discussionMaxWidth = .infinity
        XCTAssertEqual(changed.discussionWidth, 860)
        changed.discussionFontSize = 50; changed.terminalFontSize = -1
        XCTAssertEqual(changed.discussionTextSize, 28)
        XCTAssertEqual(changed.terminalTextSize, 10)
        changed.discussionFontSize = .nan; changed.terminalFontSize = .infinity
        XCTAssertEqual(changed.discussionTextSize, 15)
        XCTAssertEqual(changed.terminalTextSize, 14)
    }

    @MainActor func testIndependentSizesSurviveStoreReload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let model = try Coordinator(directory: dir)
            model.state.settings.discussionFontSize = 20
            model.state.settings.terminalFontSize = 17
            model.state.settings.discussionMaxWidth = 1200
            try model.persist()
        }
        let restored = try Coordinator(directory: dir)
        XCTAssertEqual(restored.state.settings.discussionTextSize, 20)
        XCTAssertEqual(restored.state.settings.terminalTextSize, 17)
        XCTAssertEqual(restored.state.settings.discussionWidth, 1200)
    }
}
