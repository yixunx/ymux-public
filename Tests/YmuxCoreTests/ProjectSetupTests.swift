import XCTest
@testable import YmuxCore

final class ProjectSetupTests: XCTestCase {
    func testCatalogIncludesFoldersAndLinksWithoutRequiringNotes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let active = root.appendingPathComponent("active")
        for name in ["active/2_beta", "active/1_alpha", "active/.hidden", "linked"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data().write(to: active.appendingPathComponent("not-a-project.md"))
        try FileManager.default.createSymbolicLink(at: active.appendingPathComponent("3_link"), withDestinationURL: root.appendingPathComponent("linked"))
        let catalog = try ProjectCatalog.load(rootPath: active.path, bindings: [:])
        XCTAssertEqual(catalog.map(\.name), ["1_alpha", "2_beta", "3_link"])
        XCTAssertEqual(catalog.last?.path, root.appendingPathComponent("linked").resolvingSymlinksInPath().path)
    }
    func testSelectionRecoversFromOtherComputerAndDelayedCatalog() {
        let projects = [Project(name: "alpha", path: "/new/alpha", workspaces: []), Project(name: "meta", path: "/new/meta", workspaces: [])]
        XCTAssertEqual(ProjectCatalog.selection(current: "/old/meta", preferred: "/new/meta", projects: projects), "/new/meta")
        XCTAssertEqual(ProjectCatalog.selection(current: "", preferred: "/old/meta", projects: projects), "/new/alpha")
        XCTAssertEqual(ProjectCatalog.selection(current: "/new/alpha", preferred: "/new/meta", projects: projects), "/new/alpha")
        XCTAssertEqual(ProjectCatalog.selection(current: "/old/meta", preferred: "", projects: []), "")
    }
    @MainActor func testDiscoveryFailureClearsOldCatalogAndRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let active = root.appendingPathComponent("active")
        try FileManager.default.createDirectory(at: active.appendingPathComponent("meta"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = active.path; c.state.settings.metaProject = "/old/computer/meta"
        await c.discoverProjectsAsync()
        XCTAssertEqual(c.projects.count, 1)
        XCTAssertEqual(c.state.settings.metaProject, c.projects[0].id)
        c.state.settings.projectRoot = root.appendingPathComponent("missing").path
        await c.discoverProjectsAsync()
        XCTAssertTrue(c.projects.isEmpty); XCTAssertNotNil(c.projectDiscoveryError); XCTAssertFalse(c.discoveringProjects)
        c.state.settings.projectRoot = active.path
        await c.discoverProjectsAsync()
        XCTAssertEqual(c.projects.count, 1); XCTAssertNil(c.projectDiscoveryError)
    }
    func testLegacyWorkerCapIsIgnoredAndSessionAccessIsPreserved() throws {
        var settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Settings())) as! Object
        settings["maxWorkers"] = 3
        let decoded = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: settings))
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as! Object
        XCTAssertNil(encoded["maxWorkers"])
        for readOnly in [true, false] {
            let existing = Session(projectID: "p", title: "Saved", workspace: "/tmp", readOnly: readOnly)
            let loaded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(existing))
            XCTAssertEqual(loaded.readOnly, readOnly)
        }
    }
    @MainActor func testWritableDefaultAndExplicitReadOnlyUseNormalApprovals() {
        let worker = Session(projectID: "p", title: "Worker", workspace: "/tmp")
        XCTAssertFalse(worker.readOnly)
        let writable = Coordinator.startParameters(worker)
        XCTAssertEqual(writable["sandbox"] as? String, "workspace-write")
        XCTAssertEqual(writable["approvalPolicy"] as? String, "on-request")
        let readonly = Coordinator.startParameters(Session(projectID: "p", title: "Inspect", workspace: "/tmp", readOnly: true))
        XCTAssertEqual(readonly["sandbox"] as? String, "read-only")
        XCTAssertEqual(readonly["approvalPolicy"] as? String, "on-request")
    }
}
