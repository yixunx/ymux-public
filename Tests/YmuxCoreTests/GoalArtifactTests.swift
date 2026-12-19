import XCTest
@testable import YmuxCore
#if os(macOS)
import YmuxMac
#endif

final class GoalArtifactTests: XCTestCase {
    func testRemoteWorktreeKeepsHostURLAndMetadata() {
        var goal = Goal(managerID: "lead", title: "Remote")
        var tree = GoalArtifact(title: "Feature", url: "file:///home/host/feature", detail: "Branch", updatedAt: Date(timeIntervalSince1970: 2))
        tree.worktree = "/home/host/feature"
        tree.addedAt = Date(timeIntervalSince1970: 1)
        tree.finishedAt = Date(timeIntervalSince1970: 3)
        tree.pinnedAt = Date(timeIntervalSince1970: 4)
        goal.artifacts = [tree, GoalArtifact(title: "Link", url: "https://example.org")]
        let wire = HostWorkspaceMapping.goal(goal)
        XCTAssertEqual(HostWorkspaceMapping.goal(wire, entries: []).artifacts, goal.artifacts)
    }

    func testMissingWorktreeHasDirectoryURL() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("missing \(UUID())", isDirectory: true)
        let tree = GoalArtifact(title: "Missing", worktree: folder.path)
        XCTAssertEqual(tree.url, folder.absoluteString)
        XCTAssertEqual(tree.worktree, folder.path)
    }

    func testWorktreeURLsWithAndWithoutTrailingSlashMatch() throws {
        let (root, _, folder) = try repositoryWithWorktree()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = try GitWorktree.validated(folder.path)
        let url = URL(fileURLWithPath: path, isDirectory: true).absoluteString
        var saved = GoalArtifact(title: "Checkout", url: String(url.dropLast()), detail: "Keep", updatedAt: Date())
        saved.worktree = path
        saved.addedAt = saved.updatedAt
        saved.finishedAt = Date()
        saved.pinnedAt = Date()
        let entry: Object = ["title": saved.title, "worktree": path]
        XCTAssertEqual(try GoalArtifact.apply(add: [entry], remove: [], to: [saved]), [saved])
        XCTAssertEqual(try GoalArtifact.parse([entry], previous: [saved]), [saved])
        XCTAssertThrowsError(try GoalArtifact.apply(add: [entry, entry], remove: [], to: [saved]))
        var current = saved
        current.url = url
        for (artifact, reference) in [(saved, url), (current, saved.url)] {
            var list = [artifact]
            XCTAssertEqual(try GoalArtifact.setFinished([], unfinish: [reference], in: &list), [])
            XCTAssertFalse(list[0].isFinished)
            XCTAssertEqual(try GoalArtifact.apply(add: [], remove: [reference], to: list), [])
        }
    }

    @MainActor func testEditingAndRestoringAnOlderWorktreeUsesItsSavedID() throws {
        let (root, _, folder) = try repositoryWithWorktree()
        defer { try? FileManager.default.removeItem(at: root) }
        let (c, dir, lead, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let entry = ["title": "Checkout", "worktree": folder.path]
        let goal = try c.updateGoal(managerID: lead, args: ["title": "Work", "add_artifacts": [entry]])
        let original = try XCTUnwrap(goal.artifacts?.first)
        let legacyURL = String(original.url.dropLast())
        c.state.goals![0].artifacts![0].url = legacyURL
        try c.editGoalArtifact(goal.id, artifactID: legacyURL, title: original.title, link: folder.path, detail: "", expectedRevision: goal.revision)
        XCTAssertEqual(c.state.goals![0].revision, goal.revision)
        let token = try c.removeGoalArtifact(goal.id, artifactID: legacyURL, expectedRevision: goal.revision)
        _ = try c.updateGoal(managerID: lead, args: ["goal_id": goal.id, "expected_revision": goal.revision + 1, "add_artifacts": [entry]])
        XCTAssertThrowsError(try c.undoGoalArtifactRemoval(goal.id, token: token))
        XCTAssertEqual(c.state.goals![0].artifacts?.map(\.id), [original.url])
    }

    @MainActor private func fixture() throws -> (Coordinator, URL, String, String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-artifacts-" + UUID().uuidString)
        let c = try Coordinator(directory: dir)
        var a = Session(projectID: "same", title: "Alpha", workspace: dir.path, manager: true); a.threadID = "alpha"
        var b = Session(projectID: "same", title: "Beta", workspace: dir.path, manager: true); b.threadID = "beta"
        c.state.sessions = [a, b]
        return (c, dir, a.id, b.id)
    }
    func testWebAndObsidianLinksAreValidatedAndBounded() throws {
        let links: [Object] = [
            ["title": " PR ", "url": "https://github.com/example/repo/pull/12"],
            ["title": "Document", "url": "https://quip.com/abc"],
            ["title": "Plan", "url": "https://coda.io/d/plan"],
            ["title": "Local", "url": "obsidian://open?vault=Notes&file=Plan%20%26%20report.md"]]
        let parsed = try GoalArtifact.parse(links)
        XCTAssertEqual(parsed.count, 4); XCTAssertEqual(parsed[0].title, "PR")
        XCTAssertTrue(parsed.allSatisfy { $0.destination != nil })
        for url in ["javascript:alert(1)", "data:text/html,hello", "https://", "/relative", "https://user:secret@example.com/x", "https://example.com/\n", "obsidian://new?vault=Notes&file=x", "obsidian://advanced-uri?eval=code", "obsidian://open?vault=Notes", "obsidian://open?vault=Notes&file=x&append=true", "obsidian://open?vault=Notes&vault=Other&file=x", String(repeating: "a", count: 4097)] {
            XCTAssertNil(GoalArtifact.validatedURL(url), url)
        }
        for entry: Object in [["title": " ", "url": "https://example.com"], ["title": String(repeating: "a", count: 201), "url": "https://example.com"], ["title": "Missing"], ["title": "Both", "url": "https://example.com", "path": "/tmp/note.md"]] {
            XCTAssertThrowsError(try GoalArtifact.parse([entry]))
        }
        XCTAssertThrowsError(try GoalArtifact.parse([links[0], links[0]]))
        XCTAssertEqual(try GoalArtifact.parse((0..<150).map { ["title": "Item \($0)", "url": "https://example.com/\($0)"] }).count, 150, "no limit on the number of artifacts (#170)")
        XCTAssertThrowsError(try GoalArtifact.parse([["title": "Missing file", "url": "file:///tmp/ymux-no-such-file.command"]]), "a file link must exist, like a path")
    }
    func testDisplayLinkShowsWhereAnArtifactOpens() {
        XCTAssertEqual(GoalArtifact(title: "PR", url: "https://github.com/example/repo/pull/12").displayLink, "github.com/example/repo/pull/12")
        XCTAssertEqual(GoalArtifact(title: "Site", url: "https://example.com/").displayLink, "example.com")
        XCTAssertEqual(GoalArtifact(title: "Search", url: "https://example.com/a%20b?q=1").displayLink, "example.com/a b?q=1")
        XCTAssertEqual(GoalArtifact(title: "Note", url: "obsidian://open?vault=Notes&file=Plan%20%26%20report.md").displayLink, "Obsidian · Notes/Plan & report.md")
        XCTAssertNil(GoalArtifact(title: "Tampered", url: "javascript:alert(1)").displayLink)
        XCTAssertEqual(GoalArtifact(title: "File", url: "file:///tmp/a%20b.txt").displayLink, "/tmp/a b.txt")
    }
    func testCopyLinkAndPathPerKind() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Notes"), other = root.appendingPathComponent("Other/Notes")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("Plans"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: vault.appendingPathComponent("Plans/Plan & report.md"))
        try Data("x".utf8).write(to: root.appendingPathComponent("secret.md"))
        let settings = root.appendingPathComponent("obsidian.json")
        try JSONSerialization.data(withJSONObject: ["vaults": ["a": ["path": other.path, "ts": 1], "b": ["path": vault.path, "open": true]]]).write(to: settings)
        let vaults = GoalArtifact.obsidianVaults(settings: settings)
        XCTAssertEqual(Set(vaults), [vault.path, other.path])
        XCTAssertEqual(GoalArtifact.obsidianVaults(settings: root.appendingPathComponent("missing.json")), [])

        let pr = GoalArtifact(title: "PR", url: "https://github.com/example/repo/pull/12")
        XCTAssertEqual(pr.copyableLink, "https://github.com/example/repo/pull/12"); XCTAssertNil(pr.filePath(vaults: vaults))
        let note = GoalArtifact(title: "Note", url: "obsidian://open?vault=Notes&file=Plans%2FPlan%20%26%20report.md")
        XCTAssertEqual(note.copyableLink, note.url)
        // The same-named vault without the file is skipped.
        XCTAssertEqual(note.filePath(vaults: vaults), vault.appendingPathComponent("Plans/Plan & report.md").standardizedFileURL.path)
        XCTAssertEqual(GoalArtifact(title: "No extension", url: "obsidian://open?vault=Notes&file=Plans%2FPlan%20%26%20report").filePath(vaults: vaults), note.filePath(vaults: vaults))
        XCTAssertNil(GoalArtifact(title: "Missing", url: "obsidian://open?vault=Notes&file=Gone.md").filePath(vaults: vaults))
        XCTAssertNil(GoalArtifact(title: "Escape", url: "obsidian://open?vault=Notes&file=..%2Fsecret.md").filePath(vaults: vaults))
        XCTAssertNil(note.filePath(vaults: []))
        let worktree = GoalArtifact(title: "Feature", worktree: "/tmp/feature")
        XCTAssertNil(worktree.copyableLink); XCTAssertEqual(worktree.filePath(vaults: []), "/tmp/feature")
        // A stored link that no longer validates is still copied as written.
        XCTAssertEqual(GoalArtifact(title: "Tampered", url: "file:///tmp/executable").copyableLink, "file:///tmp/executable")
    }
    func testLocalVaultPathsBecomeEncodedOpenLinksAndSymlinkEscapesFail() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-vault-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Notes & 计划"), folder = vault.appendingPathComponent("Projects")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Plan #1 & notes.md")
        try Data("Fixture".utf8).write(to: file)
        let item = try GoalArtifact.parse([["title": "Plan", "path": file.path]])[0]
        let query = URLComponents(url: item.destination!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first { $0.name == "vault" }?.value, "Notes & 计划")
        XCTAssertEqual(query.first { $0.name == "file" }?.value, "Projects/Plan #1 & notes.md")
        let outside = root.appendingPathComponent("Outside.md"); try Data().write(to: outside)
        let escape = folder.appendingPathComponent("Escape.md"); try FileManager.default.createSymbolicLink(at: escape, withDestinationURL: outside)
        for entry in [["title": "Folder", "path": folder.path], ["title": "Folder", "url": folder.absoluteString]] {
            let artifact = try GoalArtifact.parse([entry])[0]
            XCTAssertEqual(artifact.kind, .file)
            XCTAssertEqual(artifact.destination?.path, folder.resolvingSymlinksInPath().path)
        }
        for path in ["relative.md", folder.appendingPathComponent("Missing.md").path] {
            XCTAssertThrowsError(try GoalArtifact.parse([["title": "Bad", "path": path]]), path)
        }
        // Outside a vault, including through a link that leaves one, it's a local file.
        let resolved = outside.resolvingSymlinksInPath()
        for path in [outside.path, escape.path] {
            let file = try GoalArtifact.parse([["title": "File", "path": path]])[0]
            XCTAssertEqual(file.kind, .file); XCTAssertEqual(file.destination?.path, resolved.path)
            XCTAssertEqual(file.filePath(vaults: []), resolved.path); XCTAssertEqual(file.displayLink, resolved.path)
        }
    }
    func testFileLinksHaveNoHostQueryOrFragment() {
        XCTAssertNotNil(GoalArtifact.validatedURL("file:///tmp/a%20b.txt"))
        for bad in ["file://server/tmp/a.txt", "file:///tmp/a.txt?x=1", "file:///tmp/a.txt#x", "file:relative.txt"] { XCTAssertNil(GoalArtifact.validatedURL(bad), bad) }
    }
    #if os(macOS)  // LocalFileLink (UTType) is in YmuxMac
    /// Links are written by agents: only documents open directly, and nothing runs.
    func testLocalFileLinksOpenDocumentsBrowseFoldersAndRevealOtherItems() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-links-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String) throws -> URL { let url = dir.appendingPathComponent(name); try Data().write(to: url); return url }
        for name in ["a.txt", "a.md", "a.html", "a.json", "a.csv", "a.pdf", "a.png", "a.mp4", "a.log"] {
            let url = try file(name); XCTAssertEqual(LocalFileLink.action(for: url), .open(url), name)
        }
        for name in ["a.command", "a.sh", "a.py", "a.scpt", "a.swift", "a.pkg", "a.terminal", "a.webloc", "a.xyzzy", "noextension"] {
            let url = try file(name); XCTAssertEqual(LocalFileLink.action(for: url), .reveal(url), name)
        }
        let folder = dir.appendingPathComponent("Voice samples", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(LocalFileLink.action(for: folder), .openFolder(folder))
        let app = dir.appendingPathComponent("A.app"); try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        guard case .reveal(let shown) = LocalFileLink.action(for: app) else { return XCTFail("An app must not open") }
        XCTAssertEqual(shown.path, app.path)
        // The name of a link says nothing about its target.
        let target = dir.appendingPathComponent("a.command"), disguised = dir.appendingPathComponent("disguised.txt")
        try FileManager.default.createSymbolicLink(at: disguised, withDestinationURL: target)
        XCTAssertEqual(LocalFileLink.action(for: disguised), .reveal(target))
        XCTAssertEqual(LocalFileLink.action(for: dir.appendingPathComponent("missing.txt")), .missing)
    }
    #endif
    /// ymux_read_goal shows a file artifact's URL, and an agent can send it back after the file is gone.
    func testAFileArtifactCanBeSentBackAfterItsFileIsGone() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-gone-" + UUID().uuidString + ".txt"); try Data().write(to: file)
        let saved = try GoalArtifact.parse([["title": "File", "path": file.path]])
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try GoalArtifact.parse([saved[0].info], previous: saved).map(\.url), saved.map(\.url))
    }
    @MainActor func testGoalUpdatesPreserveLinksUnlessExplicitlyReplacedAndRespectOwnership() throws {
        let (c, dir, a, b) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let links: [Object] = [["title": "Pull request", "url": "https://github.com/example/repo/pull/12"]]
        let goal = try c.updateGoal(managerID: a, args: ["title": "Ship", "artifacts": links])
        XCTAssertEqual(c.goalInfo(goal)["artifact_count"] as? Int, 1)
        XCTAssertNil(c.goalInfo(goal)["artifacts"])
        XCTAssertEqual((c.goalInfo(goal, details: true)["artifacts"] as? [Object])?.first?["url"] as? String, links[0]["url"] as? String)
        XCTAssertThrowsError(try c.updateGoal(managerID: b, args: ["goal_id": goal.id, "expected_revision": goal.revision, "artifacts": []]))
        let changed = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": goal.revision, "human_actions": ["Review PR"]])
        XCTAssertEqual(changed.artifacts, goal.artifacts)
        XCTAssertThrowsError(try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": goal.revision, "artifacts": []]))
        XCTAssertThrowsError(try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": changed.revision, "artifacts": [["title": "Bad", "url": "file:///tmp/a"]]]))
        XCTAssertThrowsError(try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": changed.revision, "artifacts": "wrong type"]))
        XCTAssertEqual(c.state.goals![0].revision, changed.revision)
        XCTAssertEqual(c.state.goals![0].artifacts, goal.artifacts)
        let cleared = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": changed.revision, "artifacts": []])
        XCTAssertEqual(cleared.artifacts, [])
        XCTAssertTrue(c.state.receipts.isEmpty)
    }
    @MainActor func testAgentsAddAndRemoveArtifactsWithoutResendingTheList() throws {
        let (c, dir, a, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let tree = dir.appendingPathComponent("repo_feature")
        let many: [Object] = (0..<25).map { ["title": "Run \($0)", "url": "https://ci.example.com/runs/\($0)"] }
        var goal = try c.updateGoal(managerID: a, args: ["title": "Ship", "add_artifacts": [["title": "PR", "url": "https://github.com/o/r/pull/1", "description": "First cut"]] + many])
        XCTAssertEqual(goal.artifacts?.count, 26, "creating a goal can add artifacts, with no 20-entry limit")
        // Adding appends; the rest of the update is applied in the same call.
        goal = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": goal.revision, "human_actions": ["Review PR"],
                                                     "add_artifacts": [["title": "Design", "url": "https://example.com/design"]]])
        XCTAssertEqual(goal.artifacts?.count, 27); XCTAssertEqual(goal.artifacts?.last?.title, "Design"); XCTAssertEqual(goal.humanActions, ["Review PR"])
        // Adding an existing URL updates it in place, keeping an omitted description.
        goal = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": goal.revision, "add_artifacts": [["title": "PR (merged)", "url": "https://github.com/o/r/pull/1"]]])
        XCTAssertEqual(goal.artifacts?.count, 27); XCTAssertEqual(goal.artifacts?[0].title, "PR (merged)"); XCTAssertEqual(goal.artifacts?[0].detail, "First cut")
        // Removing by URL as ymux_read_goal shows it; names not in the list are ignored.
        goal = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": goal.revision,
                                                     "remove_artifacts": ["https://ci.example.com/runs/0", " https://ci.example.com/runs/1 ", "https://example.com/gone"]])
        XCTAssertEqual(goal.artifacts?.count, 25)
        XCTAssertFalse(goal.artifacts!.contains { $0.url.hasPrefix("https://ci.example.com/runs/0") || $0.url == "https://ci.example.com/runs/1" })
        // A worktree is removed by its path.
        let worktree = GoalArtifact(title: "Feature", worktree: tree.path)
        c.state.goals![0].artifacts!.append(worktree); c.state.goals![0].revision += 1; goal = c.state.goals![0]
        goal = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": goal.revision, "remove_artifacts": [tree.path + "/"]])
        XCTAssertFalse(goal.artifacts!.contains { $0.worktree != nil })
        // Mixing the whole-list form with add/remove, bad entries and duplicates reject the update without changing anything.
        let before = goal
        for args: Object in [["artifacts": [], "add_artifacts": [["title": "X", "url": "https://example.com/x"]]],
                             ["add_artifacts": [["title": "Bad", "url": "file:///tmp/a"]], "human_actions": ["Lost?"]],
                             ["add_artifacts": [["title": "X", "url": "https://example.com/x"], ["title": "Y", "url": "https://example.com/x"]]],
                             ["remove_artifacts": "https://example.com/design"]] {
            XCTAssertThrowsError(try c.updateGoal(managerID: a, args: args.merging(["goal_id": goal.id, "expected_revision": goal.revision]) { $1 }), "\(args)")
        }
        XCTAssertEqual(c.state.goals![0], before)
    }
    @MainActor func testArtifactsPersistAcrossRestartAndDoneGoalsRemainReadable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-artifact-disk-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var owner: Coordinator? = try Coordinator(directory: root)
        let manager = Session(projectID: "meta", title: "Manager", workspace: root.path, manager: true)
        owner!.state.sessions = [manager]
        let old = Goal(managerID: manager.id, title: "Legacy")
        XCTAssertNil(try JSONDecoder().decode(Goal.self, from: JSONEncoder().encode(old)).artifacts)
        let goal = try owner!.updateGoal(managerID: manager.id, args: ["title": "Shipped", "artifacts": [["title": "Design", "url": "https://coda.io/d/design"]]])
        try owner!.setGoalStatus(goal.id, status: "done"); owner = nil
        let c = try Coordinator(directory: root), saved = c.state.goals![0]
        XCTAssertEqual(saved.artifacts, goal.artifacts); XCTAssertEqual(saved.status, "done")
        let details = try c.goalTool("ymux_read_goal", managerID: manager.id, args: ["goal_id": goal.id]) as! Object
        XCTAssertEqual((details["artifacts"] as? [Object])?.count, 1)
        XCTAssertThrowsError(try c.updateGoal(managerID: manager.id, args: ["goal_id": goal.id, "expected_revision": saved.revision, "artifacts": []]))
    }
    private func git(_ arguments: [String], in folder: URL) throws {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git"); process.arguments = ["-C", folder.path] + arguments
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.start().wait()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }
    /// A repository with one commit and a linked worktree beside it.
    private func repositoryWithWorktree() throws -> (root: URL, repo: URL, worktree: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-worktree-" + UUID().uuidString).resolvingSymlinksInPath()
        let repo = root.appendingPathComponent("repo"), worktree = root.appendingPathComponent("repo_feature")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try Data("hello".utf8).write(to: repo.appendingPathComponent("README"))
        try git(["add", "README"], in: repo)
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "init"], in: repo)
        try git(["worktree", "add", "-q", "-b", "feature", worktree.path], in: repo)
        return (root, repo, worktree)
    }
    func testWorktreeArtifactsAcceptOnlyLinkedWorktreesAndRemoveDeletesTheFolder() throws {
        let (root, repo, worktree) = try repositoryWithWorktree(); defer { try? FileManager.default.removeItem(at: root) }
        let item = try GoalArtifact.parse([["title": "Feature", "worktree": worktree.path, "description": "Branch feature"]])[0]
        XCTAssertEqual(item.worktree, worktree.path); XCTAssertEqual(item.detail, "Branch feature")
        XCTAssertNil(item.destination); XCTAssertEqual(item.displayLink, worktree.path)
        XCTAssertEqual(item.info["worktree"] as? String, worktree.path); XCTAssertNil(item.info["url"])
        // The info form round-trips through parse.
        XCTAssertEqual(try GoalArtifact.parse([item.info], previous: [item]), [item])
        for path in [repo.path, root.path, "relative", root.appendingPathComponent("missing").path] {
            XCTAssertThrowsError(try GoalArtifact.parse([["title": "Bad", "worktree": path]]), path)
        }
        XCTAssertThrowsError(try GoalArtifact.parse([["title": "Both", "worktree": worktree.path, "url": "https://example.com"]]))
        // Uncommitted and untracked work goes with the folder; the repository and branch stay.
        try Data("changed".utf8).write(to: worktree.appendingPathComponent("README"))
        try Data("new".utf8).write(to: worktree.appendingPathComponent("scratch.txt"))
        try GitWorktree.remove(worktree.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("README").path))
        XCTAssertNoThrow(try git(["rev-parse", "--verify", "feature"], in: repo))
        XCTAssertNoThrow(try GitWorktree.remove(worktree.path))
        XCTAssertThrowsError(try GitWorktree.remove(repo.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.path))
    }
    func testDescriptionsAndUpdateTimesFollowChanges() throws {
        let earlier = Date(timeIntervalSince1970: 1000), later = Date(timeIntervalSince1970: 2000)
        let first = try GoalArtifact.parse([["title": "PR", "url": "https://github.com/example/repo/pull/12", "description": "Fix"],
                                            ["title": "Doc", "url": "https://example.com/doc"]], now: earlier)
        XCTAssertEqual(first.map(\.updatedAt), [earlier, earlier]); XCTAssertEqual(first[0].detail, "Fix")
        // Unchanged entries keep their time; an omitted description is kept; a changed one updates the time.
        let second = try GoalArtifact.parse([["title": "PR", "url": "https://github.com/example/repo/pull/12"],
                                             ["title": "Doc", "url": "https://example.com/doc", "description": "Draft"]], previous: first, now: later)
        XCTAssertEqual(second[0], first[0]); XCTAssertEqual(second[1].detail, "Draft"); XCTAssertEqual(second[1].updatedAt, later)
        // Old artifacts without a time aren't backfilled while they stay the same.
        let legacy = GoalArtifact(title: "Old", url: "https://example.com/old")
        XCTAssertNil(try GoalArtifact.parse([["title": "Old", "url": legacy.url]], previous: [legacy], now: later)[0].updatedAt)
        XCTAssertNil(try JSONDecoder().decode(GoalArtifact.self, from: Data(#"{"title":"Old","url":"https://example.com/old"}"#.utf8)).detail)
        XCTAssertThrowsError(try GoalArtifact.parse([["title": "Long", "url": "https://example.com", "description": String(repeating: "a", count: 2001)]]))
    }
    @MainActor func testUserCanEditAndDeleteArtifacts() throws {
        let (c, dir, a, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: a, args: ["title": "Ship", "artifacts": [["title": "PR", "url": "https://github.com/example/repo/pull/12"], ["title": "Doc", "url": "https://example.com/doc"]]])
        let id = goal.artifacts![0].id
        XCTAssertThrowsError(try c.editGoalArtifact(goal.id, artifactID: id, title: "PR", link: "https://example.com/doc", detail: "", expectedRevision: goal.revision))
        XCTAssertThrowsError(try c.editGoalArtifact(goal.id, artifactID: id, title: "PR", link: "javascript:alert(1)", detail: "", expectedRevision: goal.revision))
        XCTAssertThrowsError(try c.editGoalArtifact(goal.id, artifactID: id, title: "PR", link: id, detail: "", expectedRevision: goal.revision - 1))
        try c.editGoalArtifact(goal.id, artifactID: id, title: "Pull request", link: "https://github.com/example/repo/pull/13", detail: "Second try", expectedRevision: goal.revision)
        var saved = c.state.goals![0]
        XCTAssertEqual(saved.artifacts!.map(\.title), ["Pull request", "Doc"]); XCTAssertEqual(saved.artifacts![0].detail, "Second try")
        XCTAssertGreaterThanOrEqual(saved.artifacts![0].updatedAt!, goal.artifacts![0].updatedAt!); XCTAssertEqual(saved.revision, goal.revision + 1)
        try c.deleteGoalArtifact(goal.id, artifactID: saved.artifacts![1].id, expectedRevision: saved.revision)
        saved = c.state.goals![0]
        XCTAssertEqual(saved.artifacts!.map(\.title), ["Pull request"])
        XCTAssertThrowsError(try c.deleteGoalArtifact(goal.id, artifactID: "https://example.com/doc", expectedRevision: saved.revision))
    }
    @MainActor private func extendedFixture() throws -> (Coordinator, URL, String, String, Goal) {
        let (c, dir, a, b) = try fixture()
        return (c, dir, a, b, try c.updateGoal(managerID: a, args: ["title": "Review", "human_actions": ["Review"]]))
    }
    func testSectionsListWorktreesPullRequestsLinksThenNotesNewestAddedFirst() {
        func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
        var pr1 = GoalArtifact(title: "PR 1", url: "https://github.com/o/r/pull/1", updatedAt: at(50)); pr1.addedAt = at(10)
        var pr2 = GoalArtifact(title: "PR 2", url: "https://ghe.example.com/team/app/pull/2/files", updatedAt: at(20)); pr2.addedAt = at(20)
        let issue = GoalArtifact(title: "Issue", url: "https://github.com/o/r/issues/3", updatedAt: at(30))
        let legacyA = GoalArtifact(title: "Old A", url: "https://example.com/a"), legacyB = GoalArtifact(title: "Old B", url: "https://example.com/b")
        let note = GoalArtifact(title: "Note", url: "obsidian://open?vault=V&file=N.md", updatedAt: at(5))
        let a = GoalArtifact(title: "Worktree A", worktree: "/tmp/a", updatedAt: at(1)), b = GoalArtifact(title: "Worktree B", worktree: "/tmp/b", updatedAt: at(2))
        let sections = GoalArtifact.sections([pr1, a, legacyA, note, issue, b, pr2, legacyB])
        XCTAssertEqual(sections.map(\.kind), [.worktree, .pullRequest, .link, .note])
        // Added time wins over a later change (PR 1 changed at 50 but was added at 10);
        // undated entries come last, the most recently recorded first.
        XCTAssertEqual(sections.map { $0.artifacts.map(\.title) }, [["Worktree B", "Worktree A"], ["PR 2", "PR 1"], ["Issue", "Old B", "Old A"], ["Note"]])
        XCTAssertEqual(GoalArtifact.sections([issue]).map(\.kind), [.link])
        XCTAssertTrue(GoalArtifact.sections([]).isEmpty)
    }
    func testAddedTimeSurvivesChangesAndOlderEntriesFreezeTheirLastChange() throws {
        let earlier = Date(timeIntervalSince1970: 1000), later = Date(timeIntervalSince1970: 2000)
        let first = try GoalArtifact.parse([["title": "PR", "url": "https://github.com/o/r/pull/1"]], now: earlier)
        XCTAssertEqual(first[0].addedAt, earlier)
        let renamed = try GoalArtifact.parse([["title": "PR (ready)", "url": "https://github.com/o/r/pull/1"]], previous: first, now: later)
        XCTAssertEqual(renamed[0].updatedAt, later); XCTAssertEqual(renamed[0].addedAt, earlier)
        let added = try GoalArtifact.apply(add: [["title": "Doc", "url": "https://example.com/doc"], ["title": "PR (merged)", "url": "https://github.com/o/r/pull/1"]], remove: [], to: renamed, now: later)
        XCTAssertEqual(added.map(\.addedAt), [earlier, later])
        // Data from before #171 has only an update time; it becomes the added time from the next change on.
        let old = GoalArtifact(title: "Old", url: "https://example.com/old", updatedAt: earlier)
        XCTAssertEqual(try GoalArtifact.parse([["title": "Old v2", "url": old.url]], previous: [old], now: later)[0].addedAt, earlier)
    }
    @MainActor func testUserEditsKeepTheAddedTime() throws {
        let (c, dir, a, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let goal = try c.updateGoal(managerID: a, args: ["title": "Ship", "artifacts": [["title": "PR", "url": "https://github.com/o/r/pull/1"]]])
        let added = try XCTUnwrap(goal.artifacts![0].addedAt)
        try c.editGoalArtifact(goal.id, artifactID: goal.artifacts![0].id, title: "PR", link: "https://github.com/o/r/pull/2", detail: "Moved", expectedRevision: goal.revision)
        XCTAssertEqual(c.state.goals![0].artifacts![0].addedAt, added)
    }
    func testPullRequestLinksAreReadForGitHubAndEnterpriseHosts() {
        func pr(_ text: String) -> PullRequest? { GoalArtifact(title: "x", url: text).pullRequest }
        XCTAssertEqual(pr("https://github.com/Owner/Repo/pull/12"), PullRequest(URL(string: "https://github.com/owner/repo/pull/12")!))
        XCTAssertEqual(pr("https://ghe.corp.example/team/app/pull/7/files")?.repository, GitRepository(host: "ghe.corp.example", owner: "team", name: "app"))
        XCTAssertEqual(pr("https://ghe.corp.example/team/app/pull/7/files")?.number, 7)
        for text in ["https://github.com/o/r/issues/1", "https://github.com/o/r/pull/x", "https://github.com/o/r/pulls", "https://github.com/o/r/pull/0", "obsidian://open?vault=V&file=pull"] {
            XCTAssertNil(pr(text), text)
        }
        XCTAssertNil(GoalArtifact(title: "Tree", worktree: "/tmp/o/r/pull/1").pullRequest)
        XCTAssertEqual(GoalArtifact(title: "x", url: "https://github.com/o/r/pull/1").kind, .pullRequest)
        let expected = GitRepository(host: "ghe.corp.example", owner: "team", name: "app")
        for remote in ["https://ghe.corp.example/team/app.git", "https://user@ghe.corp.example/Team/App", "git@ghe.corp.example:team/app.git", "ssh://git@ghe.corp.example:2222/team/app.git"] {
            XCTAssertEqual(GitRepository(remote: remote), expected, remote)
        }
        for remote in ["/srv/git/app.git", "https://ghe.corp.example/app.git", "https://ghe.corp.example/a/b/c.git"] { XCTAssertNil(GitRepository(remote: remote), remote) }
    }
    /// The remote is a local bare repository standing in for GitHub through
    /// `url.<base>.insteadOf`, with `refs/pull/N/head` refs like GitHub keeps.
    func testWorktreesArePairedWithThePullRequestsMadeFromThem() throws {
        let (root, repo, worktree) = try repositoryWithWorktree(); defer { try? FileManager.default.removeItem(at: root) }
        let bare = root.appendingPathComponent("remote.git"), other = root.appendingPathComponent("repo_other")
        try git(["init", "-q", "--bare", bare.path], in: root)
        try git(["remote", "add", "origin", "https://ghe.corp.example/team/app.git"], in: repo)
        try git(["config", "url.\(bare.path).insteadOf", "https://ghe.corp.example/team/app.git"], in: repo)
        try Data("feature".utf8).write(to: worktree.appendingPathComponent("README"))
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-am", "feature"], in: worktree)
        try git(["push", "-q", "-u", "origin", "feature"], in: worktree)
        try git(["worktree", "add", "-q", "-b", "other", other.path], in: repo)
        // PR 5 is the feature branch; PR 6 is main, which the "other" worktree is still at.
        try git(["update-ref", "refs/pull/5/head", "refs/heads/feature"], in: bare)
        try git(["push", "-q", "origin", "main"], in: repo)
        try git(["update-ref", "refs/pull/6/head", "refs/heads/main"], in: bare)
        // Local commits after pushing still match through the upstream branch.
        try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", "wip"], in: worktree)
        func link(_ text: String) -> (url: String, pullRequest: PullRequest) { (text, PullRequest(URL(string: text)!)!) }
        let links = GitWorktree.pullRequestLinks(worktrees: [worktree.path, other.path, root.appendingPathComponent("gone").path], pullRequests: [
            link("https://ghe.corp.example/team/app/pull/5"), link("https://ghe.corp.example/team/app/pull/6"),
            link("https://ghe.corp.example/team/app/pull/9"), link("https://github.com/someone/else/pull/5"),
        ])
        XCTAssertEqual(links, [worktree.path: ["https://ghe.corp.example/team/app/pull/5"], other.path: ["https://ghe.corp.example/team/app/pull/6"]])
    }
    /// #236: which pull request a reviewed checkout's work is in, on GitHub or
    /// GitHub Enterprise, read from `refs/pull/N/head` with the remote standing in
    /// through `url.<base>.insteadOf`.
    func testACheckoutFindsThePullRequestItsWorkIsIn() throws {
        let (root, repo, worktree) = try repositoryWithWorktree(); defer { try? FileManager.default.removeItem(at: root) }
        let bare = root.appendingPathComponent("remote.git")
        try git(["init", "-q", "--bare", bare.path], in: root)
        let remote = "git@ghe.corp.example:Team/App.git"
        try git(["remote", "add", "origin", remote], in: repo)
        try git(["config", "url.\(bare.path).insteadOf", remote], in: repo)
        func commit(_ message: String, in folder: URL) throws { try git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "--allow-empty", "-m", message], in: folder) }
        try git(["push", "-q", "origin", "main"], in: repo)
        try commit("feature", in: worktree)
        // Pushed, but no pull request yet.
        try git(["push", "-q", "-u", "origin", "feature"], in: worktree)
        XCTAssertNil(try GitWorktree.pullRequest(forCheckout: worktree.path))
        try git(["update-ref", "refs/pull/5/head", "refs/heads/feature"], in: bare)
        let found = try GitWorktree.pullRequest(forCheckout: worktree.path)
        XCTAssertEqual(found?.url, "https://ghe.corp.example/team/app/pull/5")
        XCTAssertEqual(found?.label, "app#5")
        // Local commits that aren't pushed yet still belong to it.
        try commit("wip", in: worktree)
        XCTAssertEqual(try GitWorktree.pullRequest(forCheckout: worktree.path)?.number, 5)
        // A branch pushed without setting an upstream, and a pull request newer than a closed one on the same commit.
        try git(["branch", "--unset-upstream"], in: worktree)
        try git(["update-ref", "refs/pull/8/head", "refs/heads/feature"], in: bare)
        XCTAssertEqual(try GitWorktree.pullRequest(forCheckout: worktree.path)?.number, 8)
        // A new push from elsewhere that this checkout hasn't fetched: the branch on the remote still names it.
        let moved = try GitWorktree.run(["-C", bare.path, "-c", "user.name=Test", "-c", "user.email=test@example.com", "commit-tree", "-m", "elsewhere", "refs/heads/feature^{tree}"], timeout: 5).trimmingCharacters(in: .whitespacesAndNewlines)
        try git(["update-ref", "refs/heads/feature", moved], in: bare)
        try git(["update-ref", "refs/pull/8/head", moved], in: bare)
        XCTAssertEqual(try GitWorktree.pullRequest(forCheckout: worktree.path)?.number, 8)
        // A main checkout works too; its commit isn't in any pull request.
        XCTAssertNil(try GitWorktree.pullRequest(forCheckout: repo.path))
        // An unreachable remote isn't "no pull request".
        try git(["config", "url.\(root.appendingPathComponent("gone.git").path).insteadOf", remote], in: repo)
        try git(["config", "--unset", "url.\(bare.path).insteadOf"], in: repo)
        XCTAssertThrowsError(try GitWorktree.pullRequest(forCheckout: worktree.path))
    }
    func testAPullRequestLinkUsesTheHostBehindAnSSHAlias() {
        XCTAssertEqual(GitRepository.sshHostName(config: "user git\nhostname GitHub.Corp.Example\nport 22\n"), "github.corp.example")
        XCTAssertNil(GitRepository.sshHostName(config: "user git\nport 22\n"))
    }
    func testFindMatchesEveryWordAcrossNameLinkAndDescription() throws {
        let pr = GoalArtifact(title: "Fix crash", url: "https://github.com/o/r/pull/12", detail: "Café menu rework")
        let note = GoalArtifact(title: "Design", url: "obsidian://open?vault=Notes&file=Plans%2FR%C3%A9sum%C3%A9%20draft")
        let tree = GoalArtifact(title: "Worktree", worktree: "/Users/me/git/_Projects_/ymux_fix")
        let all = [pr, note, tree]
        func titles(_ query: String) -> [String] { all.filter { $0.matches(query) }.map(\.title) }
        XCTAssertEqual(titles(""), ["Fix crash", "Design", "Worktree"])
        XCTAssertEqual(titles("  "), ["Fix crash", "Design", "Worktree"])
        XCTAssertEqual(titles("CRASH"), ["Fix crash"])
        XCTAssertEqual(titles("pull/12"), ["Fix crash"])
        XCTAssertEqual(titles("cafe"), ["Fix crash"], "accents are ignored")
        XCTAssertEqual(titles("menu fix"), ["Fix crash"], "words can match different fields in any order")
        XCTAssertEqual(titles("resume draft"), ["Design"], "a percent-encoded Obsidian file name matches as shown")
        XCTAssertEqual(titles("ymux_fix"), ["Worktree"])
        XCTAssertEqual(titles("fix design"), [])
    }
    @MainActor func testFolderLinksInDiscussionAndHumanActions() throws {
        let (c, dir, manager, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let vault = dir.appendingPathComponent("Vault")
        let inside = vault.appendingPathComponent("Voice samples"), outside = dir.appendingPathComponent("tts_samples")
        for folder in [vault.appendingPathComponent(".obsidian"), inside, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let raw = "[Inside](<\(inside.path)>) [Outside](\(outside.path))"
        let goal = try c.updateGoal(managerID: manager, args: ["title": "Links", "work_state": "human", "human_actions": [raw], "ledger_message": raw])
        let saved = try XCTUnwrap(goal.humanActions.first)
        XCTAssertEqual(saved, "[Inside](\(inside.absoluteString)) [Outside](\(outside.absoluteString))")
        XCTAssertTrue(goal.ledgerEntries?.contains { $0.body == saved } == true)
        let missing = "[Missing](\(dir.path)/absent)"
        XCTAssertEqual(LedgerMarkdown.linkingLocalPaths(missing), missing)
        #if os(macOS)
        XCTAssertNil(LedgerMarkdown.attributedInline(missing).runs.first?.link)
        for text in [raw, saved] {
            XCTAssertEqual(LedgerMarkdown.attributedInline(text).runs.compactMap(\.link).map(\.path), [inside.path, outside.path])
            let html = LedgerMarkdown.render(text)
            XCTAssertTrue(html.contains("href=\"ymux-file://") && html.contains("Voice%20samples"), html)
        }
        #endif
    }

    /// #187: an action naming a note is clickable. A vault path in a Markdown link
    /// is saved as an Obsidian link; other links keep only safe destinations.
    @MainActor func testHumanActionVaultPathLinksBecomeClickableObsidianLinks() throws {
        try skipOnLinux(.markdown)
        let (c, dir, a, _) = try fixture(); defer { try? FileManager.default.removeItem(at: dir) }
        let vault = dir.appendingPathComponent("Notes"), folder = vault.appendingPathComponent("Projects/48 ymux")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let note = folder.appendingPathComponent("005_test.html"); try Data("Fixture".utf8).write(to: note)
        let outside = dir.appendingPathComponent("outside.html"); try Data().write(to: outside)
        let actions = ["阅读 [005_test.html](<\(note.path)>)，然后回复", "Check [it](\(outside.path)) and [the PR](https://github.com/example/repo/pull/12)", "Run [this](x-apple.systempreferences:com.apple.preference)"]
        let goal = try c.updateGoal(managerID: a, args: ["title": "Review", "work_state": "human", "human_actions": actions])
        let saved = goal.humanActions
        let link = URLComponents(url: try XCTUnwrap(LedgerMarkdown.attributedInline(saved[0]).runs.compactMap(\.link).first), resolvingAgainstBaseURL: false)!
        XCTAssertEqual(link.scheme, "obsidian")
        XCTAssertEqual(link.queryItems?.first { $0.name == "vault" }?.value, "Notes")
        XCTAssertEqual(link.queryItems?.first { $0.name == "file" }?.value, "Projects/48 ymux/005_test.html")
        XCTAssertEqual(LedgerMarkdown.plainInline(saved[0]), "阅读 005_test.html，然后回复")
        let links = LedgerMarkdown.attributedInline(saved[1]).runs.compactMap(\.link)
        XCTAssertEqual(links.map(\.scheme), ["file", "https"], "a file outside a vault is a file link")
        XCTAssertEqual(links[0].path, outside.resolvingSymlinksInPath().path)
        XCTAssertTrue(LedgerMarkdown.attributedInline(saved[2]).runs.allSatisfy { $0.link == nil }, "app commands are not clickable")
        // Resending the same request in path form doesn't add a duplicate action.
        let again = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": goal.revision, "human_actions": [actions[0]] + saved])
        XCTAssertEqual(again.humanActions, saved)
        // A discussion post's paths become links the same way.
        let posted = try c.updateGoal(managerID: a, args: ["goal_id": goal.id, "expected_revision": again.revision, "ledger_message": "See [it](\(outside.path))."])
        XCTAssertTrue(LedgerMarkdown.render(try XCTUnwrap(posted.ledgerEntries?.last?.body)).contains("href=\"ymux-file://"))
    }
}
