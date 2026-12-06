import Foundation
import YmuxCore

extension Probe {
    @MainActor static func goalPinFixture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-goal-pin-" + UUID().uuidString)
        let project = root.appendingPathComponent("projects/Reading")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = project.deletingLastPathComponent().path
        c.discoverProjects(); try await c.connect()
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        var ids: [String] = []
        for (title, marker) in [("Book owner", "BOOK_OWNER_READY"), ("Chapter helper", "CHAPTER_HELPER_READY"), ("Other goal owner", "OTHER_OWNER_READY")] {
            let id = try await c.createSession(projectID: project.path, title: title, workspace: project.path, manager: title != "Chapter helper", readOnly: true, parentID: title == "Chapter helper" ? ids.first : nil)
            try await c.send(id, text: "Private navigation fixture. Reply exactly \(marker). Do not use tools, create goals, delegate or do other work.")
            try await waitFor(marker, sessionID: id, coordinator: c); ids.append(id)
        }
        var book = Goal(managerID: ids[0], title: "Read a book")
        var other = Goal(managerID: ids[2], title: "Other goal")
        book.coordinatorGeneration = 0; book.automaticOwner = true; book.workState = "human"; book.humanActions = ["Review chapter"]; book.projectIDs = [project.path]
        other.coordinatorGeneration = 0; other.automaticOwner = true; other.workState = "human"; other.humanActions = ["Review other goal"]; other.projectIDs = [project.path]
        c.state.goals = [book, other]
        for i in c.state.sessions.indices {
            if c.state.sessions[i].id == ids[1] { c.state.sessions[i].goalID = book.id }
            else { c.state.sessions[i].coordinatorGoalID = c.state.sessions[i].id == ids[0] ? book.id : other.id; c.state.sessions[i].coordinatorGeneration = 0 }
        }
        c.state.supervisorUpdates = []
        try c.persist("probe.goal_pin_fixture")
        try JSONEncoder().encode(c.state).write(to: root.appendingPathComponent("seed.json"))
        print("NATIVE_DATA " + c.directory.path)
        print("PASS two human-wait goals and three real private conversations; no pins yet")
    }
}
