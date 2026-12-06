import XCTest
@testable import YmuxCore

final class ExternalEditorTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// #163: `code` existed only as `alias code=surf` in the owner's .zshrc.
    func testALauncherDefinedAsAShellAliasOpensTheFolder() throws {
        let root = try temporaryFolder()
        let bin = root.appendingPathComponent("bin"), opened = root.appendingPathComponent("opened")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let editor = bin.appendingPathComponent("fake-surf")
        try "#!/bin/sh\nprintf '%s' \"$1\" > '\(opened.path)'\n".write(to: editor, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: editor.path)
        let name = "ymux-test-code-" + UUID().uuidString.prefix(8)
        try "export PATH='\(bin.path)':$PATH\nalias \(name)=fake-surf\necho startup-banner\n".write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let folder = root.appendingPathComponent("my worktree").path

        try ExternalEditor.open(folder, with: name, shell: "/bin/zsh", environment: ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path])

        XCTAssertNil(ExternalEditor.executable(name, environment: ["PATH": "/usr/bin:/bin"]))
        XCTAssertEqual(try String(contentsOf: opened, encoding: .utf8), folder)
    }

    /// #188: the Review tab opens a file at a line, through an alias too.
    func testFilesOpenAtALineInTheirFolder() throws {
        let root = try temporaryFolder()
        let bin = root.appendingPathComponent("bin"), opened = root.appendingPathComponent("opened")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let editor = bin.appendingPathComponent("fake-editor")
        try "#!/bin/sh\nprintf '%s|' \"$@\" > '\(opened.path)'\n".write(to: editor, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: editor.path)
        let name = "ymux-test-code-" + UUID().uuidString.prefix(8)
        try "export PATH='\(bin.path)':$PATH\nalias \(name)=fake-editor\n".write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        try ExternalEditor.open(file: "/w/my tree/a.swift", line: 42, folder: "/w/my tree", with: name, shell: "/bin/zsh", environment: ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path])
        XCTAssertEqual(try String(contentsOf: opened, encoding: .utf8), "/w/my tree|--goto|/w/my tree/a.swift:42|")
        // #224: the folder comes first, so IDEA opens (or reuses) that checkout's
        // project instead of putting the file in whichever window it focused last.
        XCTAssertEqual(ExternalEditor.arguments(file: "/w/a.swift", line: 7, folder: "/w", editor: "idea"), ["/w", "--line", "7", "/w/a.swift"])
    }

    /// #224: a file from a review of worktree 2 reaches `idea` after worktree 2's
    /// folder, so IDEA opens or reuses that project rather than the window
    /// focused last. Uses a fake `idea` first on PATH and never runs a real one.
    func testIdeaGetsTheCheckoutFolderBeforeTheFile() throws {
        let root = try temporaryFolder()
        let bin = root.appendingPathComponent("bin"), opened = root.appendingPathComponent("opened")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appendingPathComponent("idea")
        try "#!/bin/sh\nprintf '%s|' \"$@\" > '\(opened.path)'\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let environment = ["PATH": bin.path + ":/usr/bin:/bin"]
        guard ExternalEditor.executable("idea", environment: environment) == fake.path else {
            return XCTFail("the fake idea isn't the one that would run; not launching anything")
        }
        try ExternalEditor.open(file: "/w/tree 2/Sources/a.swift", line: 12, folder: "/w/tree 2", with: "idea", environment: environment)
        XCTAssertEqual(try String(contentsOf: opened, encoding: .utf8), "/w/tree 2|--line|12|/w/tree 2/Sources/a.swift|")
    }

    func testAMissingLauncherSaysItWasNotFound() throws {
        let root = try temporaryFolder()
        try "".write(to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let name = "ymux-test-missing-" + UUID().uuidString.prefix(8)
        XCTAssertThrowsError(try ExternalEditor.open(root.path, with: name, shell: "/bin/zsh", environment: ["PATH": "/usr/bin:/bin", "ZDOTDIR": root.path])) { error in
            XCTAssertTrue(error.localizedDescription.contains("Couldn't find the \(name) command"), error.localizedDescription)
        }
    }

    /// Review R23-5: a symlink in the checkout can't send the editor outside it.
    func testOnlyRegularFilesInsideTheCheckoutOpen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-editor-" + UUID().uuidString)
        let checkout = root.appendingPathComponent("checkout"), outsideDir = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: checkout.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside.txt")
        try "PRIVATE FIXTURE".write(to: outside, atomically: true, encoding: .utf8)
        try "x".write(to: outsideDir.appendingPathComponent("secret.swift"), atomically: true, encoding: .utf8)
        try "let a = 1".write(to: checkout.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
        // The reviewer's repro: link.swift → a file outside; also a linked folder, and a link that stays inside.
        try FileManager.default.createSymbolicLink(atPath: checkout.appendingPathComponent("link.swift").path, withDestinationPath: outside.path)
        try FileManager.default.createSymbolicLink(atPath: checkout.appendingPathComponent("linked").path, withDestinationPath: outsideDir.path)
        try FileManager.default.createSymbolicLink(atPath: checkout.appendingPathComponent("inside.swift").path, withDestinationPath: "Sources/A.swift")
        XCTAssertTrue(checkout.appendingPathComponent("link.swift").standardizedFileURL.path.hasPrefix(checkout.path + "/"), "the old lexical check passed it")
        XCTAssertNil(ExternalEditor.containedFile("link.swift", in: checkout.path))
        XCTAssertNil(ExternalEditor.containedFile("linked/secret.swift", in: checkout.path))
        XCTAssertNil(ExternalEditor.containedFile("../outside.txt", in: checkout.path))
        XCTAssertNil(ExternalEditor.containedFile(outside.path, in: checkout.path))
        XCTAssertNil(ExternalEditor.containedFile("Sources", in: checkout.path), "a folder isn't a file")
        XCTAssertNil(ExternalEditor.containedFile("missing.swift", in: checkout.path))
        let real = try XCTUnwrap(ExternalEditor.containedFile("Sources/A.swift", in: checkout.path))
        XCTAssertTrue(real.file.hasSuffix("/checkout/Sources/A.swift") && real.file.hasPrefix(real.folder + "/"))
        XCTAssertEqual(ExternalEditor.containedFile("inside.swift", in: checkout.path)?.file, real.file, "a link inside opens its real file")
        // A checkout reached through a symlinked path (/tmp → /private/tmp) still works.
        XCTAssertNotNil(ExternalEditor.containedFile("Sources/A.swift", in: checkout.path.replacingOccurrences(of: "/private/var/", with: "/var/")))
    }
}
