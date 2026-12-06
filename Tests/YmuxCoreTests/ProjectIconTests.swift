import XCTest
#if os(macOS)
import AppKit
#endif
import CSQLite
@testable import YmuxCore

final class ProjectIconTests: XCTestCase {
    func testAutomaticIconsUseNamesThenDescriptionsWithWholeWords() {
        XCTAssertEqual(ProjectIcon.suggest(name: "01_support_issues").id, "support")
        XCTAssertEqual(ProjectIcon.suggest(name: "Other-Bugs").id, "support")
        XCTAssertEqual(ProjectIcon.suggest(name: "Piano_Practice", description: "Build an app").id, "piano")
        XCTAssertEqual(ProjectIcon.suggest(name: "Alpha", description: "Plan a vacation itinerary").id, "travel")
        XCTAssertEqual(ProjectIcon.suggest(name: "Reading", description: "Support reading habits").id, "reading")
        XCTAssertEqual(ProjectIcon.suggest(name: "Happy carpet").id, "folder") // no app/car substring matches
        XCTAssertEqual(ProjectIcon.suggest(name: "Unknown").id, "folder")
    }
    #if os(macOS)  // SF Symbols via NSImage
    func testEveryChoiceHasAnAvailableNativeSymbol() {
        XCTAssertEqual(Set(ProjectIcon.choices.map(\.id)).count, ProjectIcon.choices.count)
        for icon in ProjectIcon.choices { XCTAssertNotNil(NSImage(systemSymbolName: icon.symbol, accessibilityDescription: nil), icon.symbol) }
    }
    #endif
    func testSpecificTopicsWinWithoutOverridingNamePriorityOrWordBoundaries() {
        for (name, expected) in [("Guitar music lessons", "guitar"), ("Music piano", "piano"),
                                 ("Hiking travel plans", "hiking"), ("Learn languages", "language"),
                                 ("Software PostgreSQL database", "database"), ("App security", "security"),
                                 ("Photography course", "photography"), ("Cycling fitness", "cycling"),
                                 ("Machine-learning", "ai"), ("GÜITAR_music", "guitar")] {
            XCTAssertEqual(ProjectIcon.suggest(name: name).id, expected, name)
        }
        XCTAssertEqual(ProjectIcon.suggest(name: "Music", description: "Guitar practice").id, "music")
        XCTAssertEqual(ProjectIcon.suggest(name: "Alpha", description: "Guitar music lessons").id, "guitar")
        XCTAssertEqual(ProjectIcon.suggest(name: "cloudberry catering", description: "Uncategorized").id, "folder")
        XCTAssertEqual(ProjectIcon.suggest(name: "Guitar piano").id, ProjectIcon.suggest(name: "Piano guitar").id)
    }
    func testPickerSearchFindsTitlesAliasesAndSymbolsWithoutChangingAutomaticRules() {
        XCTAssertEqual(ProjectIcon.matching("  "), ProjectIcon.choices)
        XCTAssertEqual(ProjectIcon.matching("GÜIT").map(\.id), ["music", "guitar"])
        XCTAssertEqual(ProjectIcon.matching("postgres").map(\.id), ["database"])
        XCTAssertEqual(ProjectIcon.matching("figure hiking").map(\.id), ["hiking"])
        XCTAssertTrue(ProjectIcon.matching("no-such-icon-zzzz").isEmpty)
        XCTAssertEqual(ProjectIcon.suggest(name: "guit").id, "folder")
    }
    @MainActor func testNewChoiceSurvivesRestartAndAutomaticReset() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("data")
        let id = root.appendingPathComponent("projects/Alpha").path
        try autoreleasepool {
            let c = try Coordinator(directory: directory)
            c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
            try c.setProjectIcon(id, iconID: "guitar")
        }
        let restored = try Coordinator(directory: directory); restored.discoverProjects()
        XCTAssertEqual(restored.projectIcon(id).id, "guitar")
        try restored.setProjectIcon(id, iconID: nil)
        XCTAssertEqual(restored.projectIcon(id).id, "folder")
    }
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-icons-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/Alpha"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/Support_issues"), withIntermediateDirectories: true)
        return root
    }
    func testCatalogReadsOnlyBoundedGoalSectionAndHandlesMissingNotes() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("projects/Alpha/PROJECT.md")
        try "# Alpha\n## Goal\nLearn to play piano.\n## TODO\nFix support bugs\n".write(to: file, atomically: true, encoding: .utf8)
        var projects = try ProjectCatalog.load(rootPath: root.appendingPathComponent("projects").path, bindings: [:])
        XCTAssertEqual(projects.first { $0.name == "Alpha" }?.suggestedIconID, "piano")
        XCTAssertEqual(projects.first { $0.name == "Support_issues" }?.suggestedIconID, "support")
        try (String(repeating: " ", count: 16_384) + "\n## Goal\nTravel\n").write(to: file, atomically: true, encoding: .utf8)
        projects = try ProjectCatalog.load(rootPath: root.appendingPathComponent("projects").path, bindings: [:])
        XCTAssertEqual(projects.first { $0.name == "Alpha" }?.suggestedIconID, "folder")
    }
    @MainActor func testOverridePersistsAndUpdatesGoalAndNavigationWithoutChangingGoal() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        let alpha = root.appendingPathComponent("projects/Alpha").path, support = root.appendingPathComponent("projects/Support_issues").path
        let goal = try c.createGoal(title: "Example", detail: "", projectIDs: [alpha, support], workState: .human, humanAction: "Review")
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let before = try encoder.encode(c.state.goals)
        try c.setProjectIcon(alpha, iconID: "music")
        XCTAssertEqual(c.projectIcon(alpha).id, "music"); XCTAssertEqual(c.goalIcon(goal).id, "music")
        XCTAssertEqual(try encoder.encode(c.state.goals), before)
        XCTAssertEqual(c.navigationTargets().first { $0.targetID == goal.id }?.iconSymbol, "music.note")
        XCTAssertEqual(c.navigationTargets().first { $0.targetID == alpha }?.iconSymbol, "music.note")
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).projectIcons?[alpha], "music")
        c.discoverProjects(); XCTAssertEqual(c.projectIcon(alpha).id, "music")
        try c.setGoalProjects(goal.id, projectIDs: [support, alpha], expectedRevision: goal.revision)
        XCTAssertEqual(c.goalIcon(c.state.goals!.first!).id, "support")
        try c.setProjectIcon(alpha, iconID: nil)
        XCTAssertEqual(c.projectIcon(alpha).id, "folder"); XCTAssertNil(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).projectIcons?[alpha])
        XCTAssertTrue(c.state.sessions.isEmpty); XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testUnknownChoiceAndMissingProjectDoNotMutateState() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        XCTAssertThrowsError(try c.setProjectIcon(c.projects[0].id, iconID: "unknown.symbol"))
        XCTAssertThrowsError(try c.setProjectIcon("missing", iconID: "music"))
        XCTAssertNil(c.state.projectIcons)
        c.state.projectIcons = [c.projects[0].id: "future-icon"]
        XCTAssertEqual(c.projectIcon(c.projects[0].id).id, "folder")
    }
    @MainActor func testFailedSaveRestoresPreviousSelection() throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        let id = c.projects[0].id
        try c.setProjectIcon(id, iconID: "music")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("data/ymux.sqlite").path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER fail_icon_save BEFORE UPDATE ON meta BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try c.setProjectIcon(id, iconID: "travel"))
        XCTAssertEqual(c.projectIcon(id).id, "music")
        XCTAssertEqual(try StoreReadback.snapshot(root.appendingPathComponent("data/ymux.sqlite")).projectIcons?[id], "music")
    }
    func testOldSnapshotsAndProjectsDecodeWithoutIconFields() throws {
        let data = try JSONEncoder().encode(Snapshot())
        let restored = try JSONDecoder().decode(Snapshot.self, from: data)
        XCTAssertNil(restored.projectIcons)
        let project = try JSONDecoder().decode(Project.self, from: Data(#"{"name":"Alpha","path":"/tmp/Alpha","workspaces":[]}"#.utf8))
        XCTAssertNil(project.suggestedIconID)
    }
}

/// Agents pick project icons at creation and can fill in keyword guesses afterwards.
final class AgentProjectIconTests: XCTestCase {
    @MainActor private func fixture() throws -> (Coordinator, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-agent-icons-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/10_Habit_Growth"), withIntermediateDirectories: true)
        try "# 10_Habit_Growth\n\n## Goal\n\nA long-running project to track habit growth.\n".write(to: root.appendingPathComponent("projects/10_Habit_Growth/PROJECT.md"), atomically: true, encoding: .utf8)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        return (c, root)
    }
    @MainActor func testCreateWithIconSavesChoiceAndUnknownIconCreatesNothing() throws {
        let (c, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(try c.projectIconTool("ymux_create_project", args: ["name": "52_Receipts", "goal": "Sort expense receipts", "icon": "not-an-icon"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("projects/52_Receipts").path))
        let created = try c.projectIconTool("ymux_create_project", args: ["name": "52_Receipts", "goal": "Sort expense receipts", "icon": "payments"]) as! Object
        let id = string(created["id"])
        XCTAssertEqual(created["icon"] as? String, "payments"); XCTAssertNil(created["icon_warning"])
        XCTAssertEqual(c.projectIcon(id).id, "payments"); XCTAssertTrue(c.projectIconIsChosen(id))
        let plain = try c.projectIconTool("ymux_create_project", args: ["name": "53_Plain", "goal": "Misc"]) as! Object
        XCTAssertEqual(plain["icon"] as? String, "folder"); XCTAssertFalse(c.projectIconIsChosen(string(plain["id"])))
    }
    @MainActor func testSetIconReplacesKeywordGuessAndListsChoices() throws {
        let (c, root) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let id = c.projects.first { $0.name == "10_Habit_Growth" }!.id
        XCTAssertEqual(c.projectIcon(id).id, "running"); XCTAssertFalse(c.projectIconIsChosen(id))
        XCTAssertThrowsError(try c.projectIconTool("ymux_set_project_icon", args: ["project_id": id, "icon": ""]))
        XCTAssertThrowsError(try c.projectIconTool("ymux_set_project_icon", args: ["project_id": "missing", "icon": "family"]))
        _ = try c.projectIconTool("ymux_set_project_icon", args: ["project_id": id, "icon": "family"])
        XCTAssertEqual(c.projectIcon(id).id, "family"); XCTAssertTrue(c.projectIconIsChosen(id))
        let choices = try c.projectIconTool("ymux_list_project_icons", args: [:]) as! [Object]
        XCTAssertEqual(choices.count, ProjectIcon.choices.count)
        XCTAssertTrue(choices.contains { $0["id"] as? String == "family" && $0["title"] as? String == "Family" })
        let names = Set(Coordinator.tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["ymux_list_project_icons", "ymux_set_project_icon"]))
    }
}
