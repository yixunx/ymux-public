import XCTest
@testable import YmuxCore
#if os(macOS)
@testable import YmuxMac
#endif

final class ObsidianWorkspaceTests: XCTestCase {
    private func target(_ name: String) -> ObsidianProjectTarget {
        .init(vault: "Notes", project: name, file: "_Projects_/active/\(name)/PROJECT.md", plugin: .projectWorkspaces)
    }
    func testResolveVaultAndRoundTripSpecialFolderNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = root.appendingPathComponent("Notes & references")
        let project = vault.appendingPathComponent("Projects/A 'quoted' & 日本")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let legacy = vault.appendingPathComponent(".obsidian/plugins/xmux-workspaces")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data().write(to: legacy.appendingPathComponent("main.js"))
        let legacyValue = try XCTUnwrap(ObsidianProjectTarget.resolve(projectPath: project.path))
        XCTAssertEqual(legacyValue.plugin, .legacyXmux)
        XCTAssertEqual(legacyValue.url.host, "xmux-open")
        XCTAssertTrue(legacyValue.cliArguments?.last?.contains(#"app.plugins.plugins["xmux-workspaces"]"#) == true)
        let plugin = vault.appendingPathComponent(".obsidian/plugins/project-workspaces")
        try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data().write(to: plugin.appendingPathComponent("main.js"))
        let value = try XCTUnwrap(ObsidianProjectTarget.resolve(projectPath: project.path))
        XCTAssertEqual(value.vault, "Notes & references")
        XCTAssertEqual(value.project, "A 'quoted' & 日本")
        XCTAssertEqual(value.plugin, .projectWorkspaces, "the renamed plugin wins when both are installed")
        XCTAssertEqual(value.url.host, "project-workspaces")
        XCTAssertTrue(value.cliArguments?.last?.contains(#"app.plugins.plugins["project-workspaces"]"#) == true)
        let query = try XCTUnwrap(URLComponents(url: value.url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "file" }?.value, "Projects/A 'quoted' & 日本/PROJECT.md")
        XCTAssertEqual(query.first { $0.name == "project" }?.value, value.project)
        XCTAssertEqual(value.cliArguments?.first, "vault=Notes & references")
        let link = root.appendingPathComponent("linked-project")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: project)
        XCTAssertEqual(ObsidianProjectTarget.resolve(projectPath: link.path), value)
        XCTAssertNil(ObsidianProjectTarget.resolve(projectPath: root.path))
        try FileManager.default.removeItem(at: plugin.appendingPathComponent("main.js"))
        try FileManager.default.removeItem(at: legacy.appendingPathComponent("main.js"))
        let fallback = try XCTUnwrap(ObsidianProjectTarget.resolve(projectPath: project.path))
        XCTAssertEqual(fallback.url.host, "open")
        XCTAssertNil(fallback.cliArguments)
    }
    #if os(macOS)  // ObsidianWorkspaceSync is in YmuxMac
    @MainActor func testRapidSelectionsCoalesceAndSameProjectDoesNotReload() async throws {
        var sent: [ObsidianProjectTarget] = []
        var finish: ((Bool) -> Void)?
        let sync = ObsidianWorkspaceSync(delay: 1_000_000, startCLI: { target, done in sent.append(target); finish = done; return true }, isActive: { false }, openURL: { _ in XCTFail("must not steal focus") })
        sync.select(target: target("A")); sync.select(target: target("B")); sync.select(target: target("C"))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(sent, [target("C")])
        finish?(true)
        sync.select(target: target("C"))
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(sent.count, 1)
    }
    #endif
    #if os(macOS)  // ObsidianWorkspaceSync is in YmuxMac
    @MainActor func testInFlightDeliverySerializesLatestSelection() async throws {
        var sent: [ObsidianProjectTarget] = []; var completions: [(Bool) -> Void] = []
        let sync = ObsidianWorkspaceSync(delay: 0, startCLI: { value, done in sent.append(value); completions.append(done); return true }, isActive: { false }, openURL: { _ in XCTFail() })
        sync.select(target: target("A")); try await Task.sleep(nanoseconds: 20_000_000)
        sync.select(target: target("B")); sync.select(target: target("C")); try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(sent, [target("A")])
        completions[0](false)
        XCTAssertEqual(sent, [target("A"), target("C")])
        completions[1](true)
    }
    #endif
    #if os(macOS)  // ObsidianWorkspaceSync is in YmuxMac
    @MainActor func testUnavailableCLIDefersUntilObsidianIsActiveAndCancelsStaleTarget() async throws {
        var active = false; var opened: [URL] = []
        let sync = ObsidianWorkspaceSync(delay: 0, startCLI: { _, _ in false }, isActive: { active }, openURL: { opened.append($0) })
        sync.select(target: target("A")); try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(opened.isEmpty)
        sync.select(target: target("B")); try await Task.sleep(nanoseconds: 20_000_000)
        active = true; sync.obsidianActivated()
        XCTAssertEqual(opened, [target("B").url])
        sync.obsidianActivated(); XCTAssertEqual(opened.count, 1)
        active = false
        sync.select(target: target("C")); try await Task.sleep(nanoseconds: 20_000_000)
        sync.select(target: nil); active = true; sync.obsidianActivated()
        XCTAssertEqual(opened.count, 1)
    }
    #endif
    #if os(macOS)  // ObsidianWorkspaceSync is in YmuxMac
    @MainActor func testFailedCurrentCLIWaitsForActivationWithoutRetryLoop() async throws {
        var active = false; var sent = 0; var opened: [URL] = []; var finish: ((Bool) -> Void)?
        let sync = ObsidianWorkspaceSync(delay: 0, startCLI: { _, done in sent += 1; finish = done; return true }, isActive: { active }, openURL: { opened.append($0) })
        sync.select(target: target("A")); try await Task.sleep(nanoseconds: 20_000_000)
        finish?(false); XCTAssertTrue(opened.isEmpty); XCTAssertEqual(sent, 1)
        active = true; sync.obsidianActivated()
        XCTAssertEqual(opened, [target("A").url]); XCTAssertEqual(sent, 1)
    }
    #endif
}

/// A remote host's projects and notes open as their synced copies in this Mac's vault (#276).
final class LocalObsidianVaultsTests: XCTestCase {
    private var root: URL!
    private var notes: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        notes = root.appendingPathComponent("Notes")
        try make("Notes/.obsidian/plugins/project-workspaces")
        try Data().write(to: notes.appendingPathComponent(".obsidian/plugins/project-workspaces/main.js"))
        try make("Notes/_Projects_/active/48_ymux")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func make(_ path: String) throws { try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true) }
    private var vaults: LocalObsidianVaults { LocalObsidianVaults(projectRoot: notes.appendingPathComponent("_Projects_/active").path, registered: []) }

    func testRemoteProjectOpensItsCopyInTheLocalVault() throws {
        let match = vaults.project(remotePath: "/home/coder/Documents/ObsidianLocal/_Projects_/active/48_ymux")
        XCTAssertEqual(match, .found(notes.appendingPathComponent("_Projects_/active/48_ymux").path))
        guard case .found(let path) = match else { return }
        let target = try XCTUnwrap(ObsidianProjectTarget.resolve(projectPath: path))
        XCTAssertEqual(target, ObsidianProjectTarget(vault: "Notes", project: "48_ymux", file: "_Projects_/active/48_ymux/PROJECT.md", plugin: .projectWorkspaces))
        XCTAssertEqual(target.url.absoluteString, "obsidian://project-workspaces?vault=Notes&file=_Projects_/active/48_ymux/PROJECT.md&project=48_ymux")
        // A trailing slash or a dot segment names the same folder.
        XCTAssertEqual(vaults.project(remotePath: "/home/coder/V/_Projects_/./active/48_ymux/"), match)
    }

    func testLongestMatchingPathWinsAndOtherVaultsAreSearched() throws {
        try make("Notes/48_ymux")  // a same-named folder elsewhere in the vault doesn't win
        XCTAssertEqual(vaults.project(remotePath: "/srv/vault/_Projects_/active/48_ymux"), .found(notes.appendingPathComponent("_Projects_/active/48_ymux").path))
        // A remote projects folder at another place, in a vault Obsidian lists.
        try make("Work/.obsidian"); try make("Work/Areas/infra")
        let both = LocalObsidianVaults(projectRoot: notes.appendingPathComponent("_Projects_/active").path, registered: [root.appendingPathComponent("Work").path, notes.path])
        XCTAssertEqual(both.all.map(\.lastPathComponent), ["Notes", "Work"], "the projects folder's vault first, listed once")
        XCTAssertEqual(both.project(remotePath: "/home/coder/Work/Areas/infra"), .found(root.appendingPathComponent("Work/Areas/infra").path))
    }

    func testProjectNotSyncedYetNamesTheExpectedFolder() {
        XCTAssertEqual(vaults.project(remotePath: "/home/coder/Documents/ObsidianLocal/_Projects_/active/new-project"),
                       .missing(expected: notes.appendingPathComponent("_Projects_/active/new-project").path))
        // The host's own projects folder, outside any vault: nothing to expect.
        XCTAssertEqual(vaults.project(remotePath: "/home/coder/.local/share/ymux/projects/new-project"), .notFound)
        // No vault on this Mac at all.
        XCTAssertEqual(LocalObsidianVaults(projectRoot: root.path, registered: []).project(remotePath: "/home/coder/V/_Projects_/active/48_ymux"), .notFound)
        XCTAssertEqual(LocalObsidianVaults(projectRoot: "", registered: []).project(remotePath: "/home/coder/V/_Projects_/active/48_ymux"), .notFound)
    }

    /// Selecting a remote goal switches to its synced copy's workspace (#292).
    func testRemoteProjectResolvesToItsSyncedCopysWorkspace() throws {
        let local = notes.appendingPathComponent("_Projects_/active/48_ymux").path
        XCTAssertEqual(ObsidianProjectTarget.resolve(remoteProjectPath: "/home/coder/Documents/ObsidianLocal/_Projects_/active/48_ymux", vaults: vaults),
                       try XCTUnwrap(ObsidianProjectTarget.resolve(projectPath: local)))
        // Not synced yet, or nowhere in a vault: no workspace, like a local project outside the vault.
        XCTAssertNil(ObsidianProjectTarget.resolve(remoteProjectPath: "/home/coder/Documents/ObsidianLocal/_Projects_/active/new-project", vaults: vaults))
        XCTAssertNil(ObsidianProjectTarget.resolve(remoteProjectPath: "/home/coder/.local/share/ymux/projects/new-project", vaults: vaults))
    }

    #if os(macOS)  // ObsidianWorkspaceSync is in YmuxMac
    @MainActor func testSelectingRemoteGoalsSwitchesLikeLocalOnesAndUnsyncedOnesSwitchNothing() async throws {
        try make("Notes/_Projects_/active/other")
        let localA = notes.appendingPathComponent("_Projects_/active/other").path
        let remoteRoot = "/home/coder/Documents/ObsidianLocal/_Projects_/active/"
        let vaults = self.vaults
        var sent: [ObsidianProjectTarget] = []; var opened: [URL] = []
        let sync = ObsidianWorkspaceSync(delay: 0, startCLI: { target, done in sent.append(target); done(true); return true }, isActive: { true }, openURL: { opened.append($0) })
        func settle() async throws { try await Task.sleep(nanoseconds: 20_000_000) }
        // A local goal, as before.
        sync.select(projectPath: localA); try await settle()
        let local = try XCTUnwrap(ObsidianProjectTarget.resolve(projectPath: localA))
        XCTAssertEqual(sent, [local])
        // A remote goal whose project is synced switches exactly as its local copy would.
        sync.select(remoteProjectPath: remoteRoot + "48_ymux", vaults: vaults); try await settle()
        let synced = try XCTUnwrap(ObsidianProjectTarget.resolve(projectPath: notes.appendingPathComponent("_Projects_/active/48_ymux").path))
        XCTAssertEqual(sent, [local, synced])
        XCTAssertEqual(synced.cliArguments?.first, "vault=Notes")
        // Back to the local goal switches back.
        sync.select(projectPath: localA); try await settle()
        XCTAssertEqual(sent, [local, synced, local])
        // A remote project this Mac doesn't have switches nothing and opens nothing, even once Obsidian is active.
        sync.select(remoteProjectPath: remoteRoot + "new-project", vaults: vaults); try await settle()
        sync.select(remoteProjectPath: "/home/coder/.local/share/ymux/projects/p", vaults: vaults); try await settle()
        sync.select(remoteProjectPath: nil, vaults: { XCTFail("no project, no vault lookup"); return vaults }()); try await settle()
        sync.obsidianActivated()
        XCTAssertEqual(sent, [local, synced, local]); XCTAssertTrue(opened.isEmpty)
        // After one, the local goal switches again.
        sync.select(projectPath: localA); try await settle()
        XCTAssertEqual(sent, [local, synced, local, local])
    }
    #endif

    func testNoteLinkToTheRemoteVaultOpensTheLocalCopy() throws {
        try Data("# report".utf8).write(to: notes.appendingPathComponent("_Projects_/active/48_ymux/report.md"))
        let remote = try XCTUnwrap(URL(string: "obsidian://open?vault=ObsidianLocal&file=_Projects_%2Factive%2F48_ymux%2Freport"))
        guard case .found(let local) = vaults.note(remote) else { return XCTFail("\(vaults.note(remote))") }
        let items = try XCTUnwrap(URLComponents(url: local, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(local.host, "open")
        XCTAssertEqual(items, [URLQueryItem(name: "vault", value: "Notes"), URLQueryItem(name: "file", value: "_Projects_/active/48_ymux/report")])
        // A link to a vault this Mac has is left alone, whether or not the file is there.
        for url in ["obsidian://open?vault=Notes&file=missing", "https://example.com", "obsidian://open?vault=Other"] {
            XCTAssertEqual(vaults.note(try XCTUnwrap(URL(string: url))), .unchanged, url)
        }
    }

    func testNoteNotSyncedYetNamesTheExpectedFile() throws {
        let url = try XCTUnwrap(URL(string: "obsidian://open?vault=ObsidianLocal&file=_Projects_%2Factive%2F48_ymux%2F001_plan.html"))
        XCTAssertEqual(vaults.note(url), .missing(vault: "ObsidianLocal", expected: notes.appendingPathComponent("_Projects_/active/48_ymux/001_plan.html").path))
        let escaping = try XCTUnwrap(URL(string: "obsidian://open?vault=ObsidianLocal&file=..%2F..%2Fsecret"))
        XCTAssertEqual(vaults.note(escaping), .unchanged, "never a path outside the vault")
    }
}
