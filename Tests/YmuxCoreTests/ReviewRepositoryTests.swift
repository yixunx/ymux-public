import XCTest
@testable import YmuxCore

/// Reading checkouts for guided reviews (#188 review fixes).
final class ReviewRepositoryTests: XCTestCase {
    private func repository() throws -> (ReviewFixture, ReviewRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-repo-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = ReviewFixture(root: root)
        try repo.git(["init", "-q", "-b", "main"])
        try repo.write("base.txt", "base\n")
        try repo.commit("base")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (repo, try ReviewRepository.open(root.path))
    }

    /// F9: a helper that ignores SIGTERM and keeps the pipes open no longer holds a read past its deadline.
    func testATimeoutStopsTheWholeProcessGroup() throws {
        let (repo, review) = try repository()
        let helper = repo.root.deletingLastPathComponent().appendingPathComponent("stuck-upload-pack-\(UUID().uuidString).sh")
        try "#!/bin/sh\ntrap '' TERM\n/bin/sleep 5\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        defer { try? FileManager.default.removeItem(at: helper) }
        let start = Date()
        XCTAssertThrowsError(try ReviewRepository.run(review.path, ["fetch", "--upload-pack=" + helper.path, review.path], timeout: 0.2)) { error in
            XCTAssertTrue(error.localizedDescription.contains("didn't finish"), error.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5, "SIGKILL after the grace period ends it")
    }

    func testOutputAndErrorsAreBoundedAndReported() throws {
        let (_, review) = try repository()
        XCTAssertEqual(String(decoding: try ReviewRepository.run(review.path, ["rev-parse", "--is-inside-work-tree"], timeout: 10), as: UTF8.self), "true\n")
        XCTAssertThrowsError(try ReviewRepository.run(review.path, ["cat-file", "-p", "HEAD"], timeout: 10, outputLimit: 10)) { error in
            XCTAssertTrue(error.localizedDescription.contains("more than"), error.localizedDescription)
        }
        XCTAssertThrowsError(try ReviewRepository.run(review.path, ["rev-parse", "--verify", "no-such-ref"], timeout: 10)) { error in
            XCTAssertTrue(error.localizedDescription.contains("fatal"), error.localizedDescription)
        }
        // Input reaches the command.
        let blob = try ReviewRepository.run(review.path, ["cat-file", "--batch-check"], timeout: 10, input: Data("HEAD:base.txt\n".utf8))
        XCTAssertTrue(String(decoding: blob, as: UTF8.self).contains(" blob 5"))
    }

    /// F3: every untracked file keeps an entry; past the budget it is listed as not loaded.
    func testEveryUntrackedFileIsListed() throws {
        let (repo, review) = try repository()
        for n in 0...500 { try repo.write(String(format: "u%03d.txt", n), "untracked \(n)\n") }
        let all = try review.uncommitted()
        XCTAssertEqual(all.files.count, 501); XCTAssertEqual(all.files.last?.path, "u500.txt")
        XCTAssertEqual(all.addedCount, 501)
        let budgeted = try review.uncommitted(budget: 100)
        XCTAssertEqual(budgeted.files.count, 501, "a budget never drops entries")
        let unloaded = budgeted.files.filter { $0.unloadedLines != nil }
        XCTAssertGreaterThan(unloaded.count, 400); XCTAssertEqual(budgeted.addedCount, 501, "unloaded files keep their line counts")
        XCTAssertEqual(unloaded.first?.wholeReason, "not loaded (1 lines)")
        let forced = try review.uncommitted(load: ["u500.txt"], budget: 100)
        XCTAssertEqual(forced.files.last?.hunks.first?.added, ["untracked 500"], "a file the reviewer asks for is read")
    }

    /// F4: a symlink is its target path, never the content it points at.
    func testSymlinksAreNotFollowedOutOfTheCheckout() throws {
        let (repo, review) = try repository()
        let outside = repo.root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).txt")
        try Data("PRIVATE OUTSIDE CONTENT\n".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(atPath: repo.path("outside-link").path, withDestinationPath: outside.path)
        let link = try XCTUnwrap(try review.uncommitted().files.first { $0.path == "outside-link" })
        XCTAssertTrue(link.symlink); XCTAssertEqual(link.newMode, "120000")
        XCTAssertEqual(link.hunks.flatMap(\.added), [outside.path])
        XCTAssertNil(review.workingFile("outside-link"), "context never reads through a link")
        // A tracked file under a linked folder is outside the checkout too.
        let folder = repo.root.deletingLastPathComponent().appendingPathComponent("outside-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("PRIVATE\n".utf8).write(to: folder.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(atPath: repo.path("linked").path, withDestinationPath: folder.path)
        XCTAssertNil(review.workingFile("linked/secret.txt"))
        XCTAssertEqual(review.workingFile("base.txt"), ["base"])
    }

    /// F6: large untracked text isn't binary; it keeps its line count and loads on request.
    func testLargeUntrackedTextIsNotBinary() throws {
        let (repo, review) = try repository()
        let size = 4 * 1024 * 1024 + 1
        try Data(repeating: 65, count: size).write(to: repo.path("large.txt"))
        try Data([0, 1, 2]).write(to: repo.path("data.bin"))
        let files = try review.uncommitted().files
        let large = try XCTUnwrap(files.first { $0.path == "large.txt" })
        XCTAssertFalse(large.binary); XCTAssertEqual(large.unloadedLines, 1); XCTAssertEqual(large.addedCount, 1); XCTAssertEqual(large.byteSize, size)
        XCTAssertTrue(try XCTUnwrap(files.first { $0.path == "data.bin" }).binary)
        // The Unassigned page lists it with a link that loads it.
        var guide = ReviewGuide(goalID: "g", worktree: review.path)
        let head = try review.commit("HEAD")
        guide.versions = [ReviewGuideVersion(number: 1, base: head, head: head, summary: "s", leastCertain: "l", notVerified: "n", steps: [], authorID: "lead")]
        let page = ReviewPage.html(ReviewPresentation(guide: guide, source: ReviewSource.load(guide, version: nil)), view: .unassigned, expansion: ReviewExpansion())
        XCTAssertTrue(page.contains("Not loaded: 1 line (4.2 MB)"), page)
        XCTAssertTrue(page.contains("ymux-review://load?path=large.txt"))
        let loaded = try XCTUnwrap(try review.uncommitted(load: ["large.txt"]).files.first { $0.path == "large.txt" })
        XCTAssertNil(loaded.unloadedLines); XCTAssertEqual(loaded.hunks.first?.added.first?.count, size)
    }

    /// F8: a huge unchanged blob no longer hides a small diff; its context is just skipped.
    func testAHugeBlobOnlyLosesItsContext() throws {
        let (repo, review) = try repository()
        var blob = Data("before\n".utf8); blob.append(Data(repeating: 65, count: 65 * 1024 * 1024)); blob.append(10)
        try blob.write(to: repo.path("big.txt"))
        try repo.write("small.txt", "one\ntwo\n")
        let base = try repo.commit("big base")
        blob.replaceSubrange(0..<6, with: Data("after!".utf8)); try blob.write(to: repo.path("big.txt"))
        try repo.write("small.txt", "one\nTWO\n")
        let head = try repo.commit("big head")
        var guide = ReviewGuide(goalID: "g", worktree: review.path)
        guide.versions = [ReviewGuideVersion(number: 1, base: base, head: head, summary: "s", leastCertain: "l", notVerified: "n", steps: [], authorID: "lead")]
        let source = ReviewSource.load(guide, version: nil)
        XCTAssertNil(source.error)
        XCTAssertEqual(source.diff.addedCount, 2); XCTAssertEqual(source.diff.removedCount, 2)
        XCTAssertNil(source.contents["big.txt"], "over the per-file limit")
        XCTAssertEqual(source.contents["small.txt"], ["one", "TWO"], "other files keep their context")
        let html = ReviewPage.html(ReviewPresentation(guide: guide, source: source), view: .all, expansion: ReviewExpansion())
        XCTAssertTrue(html.contains("Unchanged lines aren't shown for this file"))
        XCTAssertTrue(html.contains("after!"), "the changed line is still shown")
        // The budget limits what is read, not what is listed.
        XCTAssertEqual(try review.files([(head, "small.txt"), (head, "big.txt")], budget: 3).count, 0)
    }
}
