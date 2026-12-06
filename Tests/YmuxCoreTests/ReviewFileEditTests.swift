import XCTest
@testable import YmuxCore

final class ReviewFileEditTests: XCTestCase {
    func testReviewFileEditRefusesBinaryNonUTF8AndNonRegularFiles() throws {
        let (repo, checkout, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        try Data([0xff, 0xfe, 0xfd]).write(to: repo.path("bad.txt"))
        try FileManager.default.createSymbolicLink(at: repo.path("readme-link"), withDestinationURL: repo.path("README.md"))
        try FileManager.default.createSymbolicLink(at: repo.path("sources-link"), withDestinationURL: repo.path("Sources"))
        let cases = ["Assets/icon.png": "binary", "bad.txt": "UTF-8", "readme-link": "Symbolic",
                     "sources-link/Store.swift": "Symbolic", "Sources": "regular",
                     "../outside.txt": "inside", "/etc/hosts": "inside", ".git/config": "inside",
                     "Sources/Old.swift": "no longer exists"]
        for (path, message) in cases {
            XCTAssertThrowsError(try ReviewFileEdit.read(guideID: "guide", worktree: checkout.path, path: path, line: nil), path) {
                XCTAssertTrue($0.localizedDescription.contains(message), "\(path): \($0)")
            }
        }
    }

    func testReviewFileEditPreservesPermissionsCRLFAndFinalNewline() throws {
        let (repo, checkout, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let path = "README.md", url = repo.path(path)
        let fm = FileManager.default
        for (original, expected) in [("first\r\nsecond\r\n", "first\r\nchanged\r\n"), ("first\r\nsecond", "first\r\nchanged"),
                                     ("first\nsecond\n", "first\nchanged\n"), ("\u{feff}first\r\nsecond\r\n", "\u{feff}first\r\nchanged\r\n")] {
            try Data(original.utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o751], ofItemAtPath: url.path)
            let edit = try ReviewFileEdit.read(guideID: "guide", worktree: checkout.path, path: path, line: nil)
            let before = try fm.attributesOfItem(atPath: url.path)
            let replacement = edit.text.replacingOccurrences(of: "second", with: "changed")
            guard case .saved(let change) = try edit.write(replacement) else { return XCTFail("Expected an edit") }
            XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
            XCTAssertEqual(change.before, 2...2)
            XCTAssertEqual(change.after, 2...2)
            let after = try fm.attributesOfItem(atPath: url.path)
            XCTAssertEqual(after[.posixPermissions] as? Int, 0o751)
            XCTAssertNotEqual(before[.systemFileNumber] as? UInt64, after[.systemFileNumber] as? UInt64, "write replaces the inode atomically")
            let reopened = try ReviewFileEdit.read(guideID: "guide", worktree: checkout.path, path: path, line: nil)
            guard case .unchanged = try reopened.write(reopened.text) else { return XCTFail("Unchanged text should not rewrite the file") }
        }
    }

    func testReviewFileEditDetectsExternalChangesAndAllowsExplicitOverwrite() throws {
        let (repo, checkout, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let path = "README.md"
        let edit = try ReviewFileEdit.read(guideID: "guide", worktree: checkout.path, path: path, line: 1)
        try repo.write(path, "# Agent changed the file\n")
        guard case .conflict(let current) = try edit.write("# Human changed the file\n") else { return XCTFail("Expected a conflict") }
        XCTAssertEqual(current.text, "# Agent changed the file\n")
        XCTAssertEqual(try String(contentsOf: repo.path(path), encoding: .utf8), current.text)
        try repo.write(path, "# Another edit after the prompt\n")
        guard case .conflict(let later) = try current.write("# Human changed the file\n") else { return XCTFail("A second edit should prompt again") }
        guard case .saved = try later.write("# Human changed the file\n") else { return XCTFail("Expected an explicit overwrite") }
        XCTAssertEqual(try String(contentsOf: repo.path(path), encoding: .utf8), "# Human changed the file\n")
    }

    func testReviewFileEditCannotRecreateDeletedFilesOrFollowReplacementLinks() throws {
        let (repo, checkout, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let path = "README.md", url = repo.path(path), original = repo.path("Sources/Store.swift")
        let bytes = try Data(contentsOf: original)
        let edit = try ReviewFileEdit.read(guideID: "guide", worktree: checkout.path, path: path, line: nil)
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try edit.write("Replacement")) { XCTAssertTrue($0.localizedDescription.contains("no longer exists")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
        XCTAssertThrowsError(try edit.write("Replacement")) { XCTAssertTrue($0.localizedDescription.contains("Symbolic")) }
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testReviewFileEditReplacesLineRangesAndPreservesFileBoundaries() throws {
        let (repo, checkout, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let path = "README.md", url = repo.path(path)
        let cases: [(String, ClosedRange<Int>, String, String, String, String)] = [
            ("a\nb\nc\nd\n", 2...3, "b\nc", "B\nmore", "a\nB\nmore\nd\n", "Before: lines 2-3. After: lines 2-3."),
            ("a\nb\nc\n", 1...1, "a", "A\na2", "A\na2\nb\nc\n", "Before: lines 1. After: lines 1-2."),
            ("a\nb\nc\n", 2...3, "b\nc", "last", "a\nlast\n", "Before: lines 2-3. After: lines 2."),
            ("a\nb\nc", 3...3, "c", "last\n", "a\nb\nlast", "Before: lines 3. After: lines 3."),
            ("a\r\nb\r\nc\r\nd\r\n", 2...3, "b\nc", "B\nC\nmore", "a\r\nB\r\nC\r\nmore\r\nd\r\n", "Before: lines 2-3. After: lines 2-4."),
            ("a\r\nb\nc\r\nd\n", 2...3, "b\nc", "C", "a\r\nC\nd\n", "Before: lines 2-3. After: lines 2."),
            ("a\r\nb\r\nc", 3...3, "c", "C\nmore", "a\r\nb\r\nC\r\nmore", "Before: lines 3. After: lines 3-4."),
            ("a\r\nb\r\nc", 2...3, "b\nc", "", "a", "Before: lines 2-3."),
            ("a\r\nb\r\nc\n", 2...2, "b", "", "a\r\nc\n", "Before: lines 2."),
            ("a\nb\n\nc\n", 2...3, "b\n", "B\n", "a\nB\n\nc\n", "Before: lines 2. After: lines 2."),
            ("a\n\nb\n", 2...3, "\nb", "\nB", "a\n\nB\n", "Before: lines 3. After: lines 3.")
        ]
        for (original, lines, shown, replacement, expected, detail) in cases {
            try Data(original.utf8).write(to: url)
            let edit = try ReviewFileEdit.readRange(guideID: "guide", worktree: checkout.path, path: path, lines: lines, line: lines.lowerBound)
            XCTAssertEqual(edit.text, shown)
            XCTAssertEqual(edit.lines, lines)
            guard case .saved(let change) = try edit.write(replacement) else { return XCTFail("Expected range save: \(detail)") }
            XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8), detail)
            XCTAssertEqual(change.detail, detail)
        }
    }

    func testReviewFileEditRangeConflictsWhenDiskLinesChange() throws {
        let (repo, checkout, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let path = "README.md", url = repo.path(path)
        try repo.write(path, "one\ntwo\nthree\n")
        let edit = try ReviewFileEdit.readRange(guideID: "guide", worktree: checkout.path, path: path, lines: 2...2, line: 2)
        let external = "one\nTWO\nthree\n"
        try repo.write(path, external)
        guard case .rangeConflict = try edit.write("mine") else { return XCTFail("Expected range conflict") }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), external)
        XCTAssertThrowsError(try ReviewFileEdit.readRange(guideID: "guide", worktree: checkout.path, path: path, lines: 2...2, line: 2, expected: ["two"]))
    }

    func testReviewFileEditRelocatesSmallRangeInTwentyThousandLineFile() throws {
        let (repo, checkout, _, _) = try ReviewFixture.feature()
        defer { try? FileManager.default.removeItem(at: repo.root) }
        let path = "README.md", url = repo.path(path)
        let lines = (1...20_000).map { "line \($0) • β" }
        let original = "shift\n" + lines.joined(separator: "\r\n") + "\r\n"
        try repo.write(path, original)
        let edit = try ReviewFileEdit.readRange(guideID: "guide", worktree: checkout.path, path: path,
                                                lines: 18_000...18_001, line: 18_001, expected: Array(lines[17_999...18_000]), padding: 3)
        XCTAssertEqual(edit.lines, 17_998...18_005)
        XCTAssertEqual(edit.line, 18_002)
        XCTAssertEqual(edit.text, lines[17_996...18_003].joined(separator: "\n"))
        let edited = edit.text.replacingOccurrences(of: "line 18001 • β", with: "changed")
        guard case .saved(let change) = try edit.write(edited) else { return XCTFail("Expected relocated range save") }
        XCTAssertEqual(change.before, 18_002...18_002)
        XCTAssertEqual(change.after, 18_002...18_002)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.replacingOccurrences(of: "line 18001 • β", with: "changed").utf8))
    }
}
