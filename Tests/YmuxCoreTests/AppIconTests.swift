import XCTest
@testable import YmuxCore

final class AppIconTests: XCTestCase {
    func testMissingAndUnknownPreferencesUsePaper() throws {
        let data = try JSONEncoder().encode(Settings())
        XCTAssertNil((try JSONSerialization.jsonObject(with: data) as! [String: Any])["appIcon"])
        var settings = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(settings.appIconDesign, .paper)
        settings.appIcon = "removed-design"
        XCTAssertEqual(settings.appIconDesign, .paper)
    }

    @MainActor func testBothChoicesSurviveStoreReload() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        for design in [AppIconDesign.monogram, .paper] {
            do {
                let model = try Coordinator(directory: dir)
                model.state.settings.appIcon = design.rawValue
                try model.persist()
            }
            let restored = try Coordinator(directory: dir)
            XCTAssertEqual(restored.state.settings.appIconDesign, design)
        }
    }
}
