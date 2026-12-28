import XCTest
import YmuxProtocol
@testable import ymux

final class ProviderModelsTests: XCTestCase {
    func testPiModelsGroupByVendorWithoutLosingThinkingChoices() {
        let rows = [("codex", "gpt", "high"), ("pi", "google/gemini", "low"), ("pi", "moonshotai/kimi", "off"), ("pi", "google/gemini", "high")].map { provider, model, effort in
            HostAPI.Model(id: provider + "/" + model + "/" + effort, label: model + " · " + effort, provider: provider, model: model, effort: effort)
        }
        let groups = PhoneModelGroup.groups(rows)
        XCTAssertEqual(groups.map(\.title), [nil, "Pi · google", "Pi · moonshotai"])
        XCTAssertEqual(groups[1].models.map(\.effort), ["low", "high"])
        XCTAssertEqual(Set(groups.flatMap(\.models).map(\.id)), Set(rows.map(\.id)))
    }
    func testProviderLabelsAndUnknownValues() {
        XCTAssertEqual(ProviderName.title("agy"), "Antigravity")
        XCTAssertEqual(ProviderName.title("pi"), "Pi"); XCTAssertEqual(ProviderName.title("claude"), "Claude Code")
        XCTAssertEqual(ProviderName.title("codex"), "Codex"); XCTAssertEqual(ProviderName.title("future"), "Agent")
        XCTAssertTrue(PhoneModelGroup.groups([]).isEmpty)
    }
}
