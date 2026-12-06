import XCTest
@testable import YmuxCore

/// A real git repository for the guided-review tests (#188): main has a base
/// commit and the checked-out feature branch changes it.
struct ReviewFixture {
    let root: URL
    func path(_ name: String) -> URL { root.appendingPathComponent(name) }
    func write(_ name: String, _ text: String) throws {
        try FileManager.default.createDirectory(at: path(name).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: path(name))
    }
    @discardableResult func git(_ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"] + arguments
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        let exit = try process.start()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        exit.wait()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    @discardableResult func commit(_ message: String) throws -> String {
        try git(["add", "-A"]); try git(["commit", "-q", "-m", message])
        return try git(["rev-parse", "HEAD"])
    }
    static func lines(_ prefix: String, _ count: Int) -> String { (1...count).map { "\(prefix) \($0)" }.joined(separator: "\n") + "\n" }

    /// Two separate edits in Store.swift (one with HTML in it), a new file, a test,
    /// a deleted file, a rename and a binary file, committed on `feature`.
    static func feature() throws -> (ReviewFixture, ReviewRepository, String, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-review-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let repo = ReviewFixture(root: root)
        try repo.git(["init", "-q", "-b", "main"])
        try repo.write("Sources/Store.swift", lines("store", 40))
        try repo.write("Sources/Old.swift", lines("old", 5))
        try repo.write("Sources/Moved.swift", lines("moved", 30))
        try repo.write("README.md", "# Readme\n")
        try repo.commit("base")
        try repo.git(["checkout", "-q", "-b", "feature"])
        try FileManager.default.createDirectory(at: repo.path("Assets"), withIntermediateDirectories: true)
        var store = (1...40).map { "store \($0)" }
        store[4] = "store 5 changed"; store.insert("store inserted", at: 5)
        store[30] = "store 31 <script>alert(1)</script>"
        try repo.write("Sources/Store.swift", store.joined(separator: "\n") + "\n")
        try repo.write("Sources/Draft.swift", lines("draft", 6))
        try repo.write("Tests/DraftTests.swift", lines("test", 4))
        try FileManager.default.removeItem(at: repo.path("Sources/Old.swift"))
        try repo.git(["mv", "Sources/Moved.swift", "Sources/Renamed.swift"])
        try Data([0, 1, 2, 3, 255]).write(to: repo.path("Assets/icon.png"))
        let head = try repo.commit("feature")
        let review = try ReviewRepository.open(repo.root.path)
        let base = try review.mergeBase(review.commit("main"), head)
        return (repo, review, base, head)
    }

    static func inputs(_ steps: [(String, [String])]) -> [ReviewStepInput] {
        steps.map { ReviewStepInput(title: $0.0, explanation: "Why and what to check for " + $0.0, units: $0.1) }
    }
    static func resolve(_ steps: [ReviewStepInput], _ diff: ReviewDiff, previous: ReviewGuideVersion? = nil) throws -> ReviewGuides.Saved {
        try ReviewGuides.resolve(steps, diff: diff, previous: previous, summary: "Fixes drafts", leastCertain: "The rename", notVerified: "Nothing", headLines: { _ in nil })
    }
}
