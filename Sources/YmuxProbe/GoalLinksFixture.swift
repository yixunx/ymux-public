import Foundation
import YmuxCore

extension Probe {
    /// `--goal-links-fixture DIR --ymuxd PATH` (#478): Dev data whose texts mention other goals.
    /// "Coordinate the release" (Needs you) has posts with `ymux://goal?id=` links and bare IDs to
    /// an idle, a done, a snoozed and a needs-you goal, a goal on the local `ymuxd` at PATH (data
    /// under DIR/devbox) and one that doesn't exist; its request, artifact, completion evidence
    /// and guided review mention goals too, and the remote goal mentions this Mac's.
    /// Touch DIR/offline and run `ymuxd stop` to disconnect the host. No agent can start on
    /// either side. Prints the goals' IDs and the Mac's data folder.
    @MainActor static func goalLinksFixture() async throws {
        let args = CommandLine.arguments
        func value(_ name: String) -> String? { args.firstIndex(of: name).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } }
        guard let dir = value("--goal-links-fixture"), dir.hasPrefix("/private/tmp/"), let ymuxd = value("--ymuxd") else {
            print("FAIL --goal-links-fixture DIR (under /private/tmp) --ymuxd PATH"); exit(2)
        }
        let root = URL(fileURLWithPath: dir), fm = FileManager.default
        func coordinator(_ data: URL, projects: URL, project: String) throws -> (Coordinator, Session, String) {
            let c = try Coordinator(directory: data)
            let folder = projects.appendingPathComponent(project)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try "# \(project)\n\nFixture project for goal links (#478).\n".write(to: folder.appendingPathComponent("PROJECT.md"), atomically: true, encoding: .utf8)
            c.state.settings.projectRoot = projects.path
            c.state.settings.executable = root.appendingPathComponent("no-codex-here").path
            c.state.settings.claudeExecutable = root.appendingPathComponent("no-claude-here").path
            c.discoverProjects()
            guard let id = c.projects.first?.id else { print("FAIL no project in \(projects.path)"); exit(1) }
            var lead = Session(projectID: id, title: "Lead", workspace: id, manager: true)
            lead.threadID = UUID().uuidString.lowercased(); lead.threadStartedAt = Date()
            c.state.sessions.append(lead)
            return (c, lead, id)
        }
        func goal(_ c: Coordinator, _ lead: Session, _ title: String, project: String, post: String) throws -> Goal {
            try c.updateGoal(managerID: lead.id, args: ["title": title, "detail": title + ".", "project_ids": [project], "ledger_message": post])
        }
        func edit(_ c: Coordinator, _ id: String, _ change: (inout Goal) -> Void) {
            change(&c.state.goals![c.state.goals!.firstIndex { $0.id == id }!])
        }
        func post(_ c: Coordinator, _ lead: Session, _ id: String, _ text: String) {
            edit(c, id) { $0.ledgerEntries = ($0.ledgerEntries ?? []) + [GoalLedgerEntry(author: "Lead", authorID: lead.id, kind: "message", body: text)] }
        }
        func link(_ label: String, _ id: String) -> String { "[\(label)](ymux://goal?id=\(id))" }

        let (c, mac, project) = try coordinator(root.appendingPathComponent("data"), projects: root.appendingPathComponent("projects"), project: "Release")
        let (r, host, remoteProject) = try coordinator(root.appendingPathComponent("devbox/ymuxd/state"), projects: root.appendingPathComponent("devbox/ymuxd/projects"), project: "Server")
        let main = try goal(c, mac, "Coordinate the release", project: project, post: "Split the release into goals.")
        let idle = try goal(c, mac, "Fix the sidebar sync", project: project, post: "Fixed the sync.")
        let long = try goal(c, mac, "Move every setting from the old property list to SQLite without losing <em>custom</em> shortcuts & themes", project: project, post: "Started.")
        let needs = try goal(c, mac, "Write the release notes", project: project, post: "Drafted the notes.")
        let done = try goal(c, mac, "Tidy the build scripts", project: project, post: "The scripts stop on the first error now.")
        let snoozed = try goal(c, mac, "Plan the next quarter", project: project, post: "Paused until the release is out.")
        let remote = try goal(r, host, "Upgrade the server's TLS", project: remoteProject, post: "Moved the server to TLS 1.3.")
        edit(c, needs.id) { $0.workState = "human"; $0.humanActions = ["Pick the release date"] }
        edit(c, done.id) { $0.status = "done"; $0.completedAt = Date(); $0.completionEvidence = "All scripts stop on the first error. Follow-up: \(link("the sync fix", idle.id))." }
        edit(c, snoozed.id) { $0.status = "snoozed"; $0.snoozedUntil = Date().addingTimeInterval(3 * 86400) }
        let missing = "0badcafe-1111-4222-8333-444455556666"

        post(c, mac, main.id, "A bare ID: the goal manager created goal \(remote.id.prefix(8).uppercased()) on devbox.\n\nA link: the goal manager created \(link("Server TLS", remote.id)) on devbox.")
        post(c, mac, main.id, """
        Where the parts are:

        - \(link("Sidebar sync", idle.id)) landed, and \(link("Settings", long.id)) is next: its first pass moves the shortcuts, then the themes, then everything else.
        - \(link("Release notes", needs.id)) waits for you; \(link("Build scripts", done.id)) is finished; \(link("Next quarter", snoozed.id)) is paused.
        - \(link("Old cleanup", missing)) is gone.

        | Part | Goal |
        | --- | --- |
        | Server | \(link("TLS", remote.id)) |
        | Scripts | \(link("Build scripts", done.id)) |
        """)
        post(c, mac, main.id, """
        Bare IDs: `\(idle.id.prefix(8).uppercased())` in a code span, \(done.id) in full, 在 devbox 上建好了 goal \(remote.id.prefix(8).uppercased())。

        Left alone: commit \(idle.id.prefix(8).lowercased())9f31, `git show \(idle.id.prefix(8).lowercased())`, 0badcafe, /tmp/\(idle.id.prefix(8).lowercased())/log.

        ```
        \(idle.id)
        ```
        """)
        edit(c, main.id) {
            $0.workState = "human"
            $0.humanActions = ["Decide whether \(link("Release notes", needs.id)) should wait for \(link("TLS", remote.id)), or ship without `\(long.id.prefix(8).uppercased())`"]
            $0.artifacts = [GoalArtifact(title: "Release checklist", url: "https://example.com/checklist", detail: "The steps left, after \(link("Build scripts", done.id)).")]
        }
        post(r, host, remote.id, "Waiting for \(link("Coordinate the release", main.id)) on the Mac, then `\(done.id.prefix(8).uppercased())`.")

        // A guided review whose summary, step and thread mention goals.
        let checkout = root.appendingPathComponent("git/app")
        try fm.createDirectory(at: checkout, withIntermediateDirectories: true)
        let identity = ["GIT_AUTHOR_NAME": "Fixture", "GIT_AUTHOR_EMAIL": "fixture@example.invalid", "GIT_COMMITTER_NAME": "Fixture", "GIT_COMMITTER_EMAIL": "fixture@example.invalid"]
        _ = try GoalMoveGit.run(checkout.path, ["init", "-q", "-b", "main"])
        for (branch, text) in [("main", "tls 1.2\n"), ("tls", "tls 1.3\nciphers modern\n")] {
            if branch != "main" { _ = try GoalMoveGit.run(checkout.path, ["checkout", "-q", "-b", branch]) }
            try text.write(to: checkout.appendingPathComponent("server.conf"), atomically: true, encoding: .utf8)
            _ = try GoalMoveGit.run(checkout.path, ["add", "-A"]); _ = try GoalMoveGit.run(checkout.path, ["commit", "-q", "-m", "Set " + branch], environment: identity)
        }
        let guide = try await ProbeReviewGuides.save(c, lead: mac, goalID: main.id, worktree: checkout.path, base: "main",
                                                     summary: "The client side of \(link("Server TLS", remote.id)); \(link("Build scripts", done.id)) came first.", title: "TLS 1.3 on the client")
        let comment = try await c.postReviewComment(guideID: guide, version: 1, stepID: nil, anchor: nil, text: "Which goal moves the server?")
        try await ProbeReviewGuides.reply(c, lead: mac, commentID: comment.id, text: "Goal \(remote.id.prefix(8).uppercased()) on devbox, after \(link("the sync fix", idle.id)).")

        for (side, lead, name) in [(c, mac, "mac"), (r, host, "devbox")] {
            try side.acknowledgeInbox(lead.id, ids: (side.state.supervisorUpdates ?? []).map(\.id))
            side.state.sessions[side.state.sessions.firstIndex { $0.id == lead.id }!].archived = true
            for i in side.state.goals!.indices { side.state.goals![i].unseenUpdateAt = nil; side.state.goals![i].unseenReplyAt = nil }
            if name == "mac" {
                side.state.settings.remoteHosts = [RemoteHostConfig(id: "devbox", name: "devbox",
                    command: "test ! -e '\(root.path)/offline' || { echo 'devbox is offline' >&2; exit 1; }; YMUXD_DATA='\(root.path)/devbox/ymuxd' YMUXD_HOST_NAME=devbox '\(ymuxd)' connect")]
            }
            try side.persist("fixture.goal_links")
        }
        print("GOALS main=\(main.id) idle=\(idle.id) long=\(long.id) needs=\(needs.id) done=\(done.id) snoozed=\(snoozed.id) remote=\(remote.id) guide=\(guide)")
        print(root.appendingPathComponent("data").path)
    }
}
