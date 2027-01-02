import XCTest
import YmuxProtocol
@testable import ymux

final class ArtifactsTests: XCTestCase {
    func testSectionsAndLegacyDecoding() throws {
        let old = try JSONDecoder().decode(HostAPI.Artifact.self, from: Data(#"{"title":"Site","url":"https://example.org"}"#.utf8))
        XCTAssertNil(old.appSnapshot)
        let now = Date()
        let items = ArtifactSections([
            old, .init(title: "App", url: "id", appSnapshot: "app"),
            .init(title: "Pin", url: "https://example.com", pinnedAt: now),
            .init(title: "Practice", url: "pin", finishedAt: now, pinnedAt: now.addingTimeInterval(-10), appSnapshot: "snapshot"),
            .init(title: "Done", url: "https://example.org/1", finishedAt: now),
            .init(title: "Tree", url: "file:///x/", worktree: "/x"), .init(title: "File", url: "file:///x/a%20b")
        ])
        XCTAssertEqual(items.pinned.map(\.title), ["Practice", "Pin"])
        XCTAssertEqual(items.apps.map(\.title), ["App"])
        XCTAssertEqual(items.links.map(\.title), ["Site"])
        XCTAssertEqual(items.finished.map(\.title), ["Done"])
        XCTAssertEqual(items.files.compactMap(\.macPath), ["/x/a b", "/x"])
    }

    func testSafeLinksAndToolbarActivity() {
        func item(_ url: String) -> HostAPI.Artifact { .init(title: "Link", url: url) }
        XCTAssertNil(item("obsidian://new?vault=x&file=y").externalLink)
        XCTAssertNil(item("file:///private/notes").externalLink)
        XCTAssertNil(item("https://user@example.com").externalLink)
        XCTAssertEqual(item("obsidian://open?vault=Notes&file=To%20read").readableLink, "Notes/To read")
        func agent(_ phase: String) -> HostAPI.AgentStatus {
            .init(id: phase, title: phase, role: "Worker", isLead: false, provider: "codex", phase: phase, phaseTitle: phase)
        }
        XCTAssertNil(GoalBarIcon.agentDot([agent("idle")]))
        XCTAssertEqual(GoalBarIcon.agentDot([agent("running")]), .green)
        XCTAssertEqual(GoalBarIcon.agentDot([agent("running"), agent("needsYou")]), .orange)
    }
}
