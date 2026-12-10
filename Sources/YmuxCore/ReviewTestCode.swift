import Foundation

/// Which changed lines of a guided review's diff are test code (#448), so the page can
/// show how much of a change is tests and how much is the code itself.
///
/// ymux decides by itself: a file is test code when its path follows a common
/// convention (`isTestPath`), and in Rust, where unit tests live in the file they
/// test, the items under `#[cfg(test)]` (and a whole file with `#![cfg(test)]`) are
/// test code when the file's content is at hand (`inlineRanges`). The lead can
/// correct that per unit or per file with `test_code` when it saves a guide; the
/// marks (`ReviewGuideVersion.testMarks`) win over the automatic choice and carry
/// to later versions.
public enum ReviewTestCode {
    /// Folder names that hold tests, compared lowercased.
    static let testFolders: Set<String> = ["test", "tests", "__tests__", "spec", "specs", "testdata", "__mocks__", "__snapshots__", "e2e"]

    /// A path that, by a widespread convention, holds test code: a folder such as
    /// `Tests/`, `test/`, `__tests__/`, `spec/`, `testdata/` or one named like
    /// `YmuxCoreTests/`, or a file such as `foo_test.go`, `test_foo.py`,
    /// `foo.test.ts`, `foo.spec.js`, `FooTests.swift`, `FooTest.java`,
    /// `foo_spec.rb`, `conftest.py` or a Rust `tests.rs`.
    public static func isTestPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return false }
        for folder in parts.dropLast() {
            if testFolders.contains(folder.lowercased()) { return true }
            // Swift and .NET test targets and Gradle source sets: YmuxCoreTests, App.Tests, androidTest.
            if camelSuffix(folder, "Tests") || camelSuffix(folder, "Test") { return true }
            let lower = folder.lowercased()
            if lower.hasSuffix("-tests") || lower.hasSuffix("_tests") || lower.hasSuffix(".tests") { return true }
        }
        let lower = name.lowercased()
        if lower.contains(".test.") || lower.contains(".spec.") { return true }
        let stem = name.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? name
        let lowerStem = stem.lowercased()
        if ["conftest", "tests"].contains(lowerStem) { return true }
        if lowerStem.hasPrefix("test_") { return true }
        for suffix in ["_test", "_tests", "_spec", "-test", "-spec", "_unittest"] where lowerStem.hasSuffix(suffix) { return true }
        return camelSuffix(stem, "Tests") || camelSuffix(stem, "Test") || camelSuffix(stem, "Spec")
    }

    /// `name` ends with `suffix` as a capitalized word (case matters): `DraftTests`,
    /// `YmuxUITests`, `UserSpec`, but not `Contest` or `latest`.
    private static func camelSuffix(_ name: String, _ suffix: String) -> Bool { name.hasSuffix(suffix) }

    /// Lines (numbered from 1) of a file's new content that are inline test code. Only
    /// Rust has it: an item under `#[cfg(test)]`, from the attribute to the `}` at the
    /// item's own indentation (as rustfmt writes it), or to its line when it ends in
    /// `;`; and the whole file when it starts with `#![cfg(test)]`. An item whose end
    /// can't be found that way isn't counted rather than guessed.
    public static func inlineRanges(path: String, lines: [String]) -> [ClosedRange<Int>] {
        guard path.lowercased().hasSuffix(".rs"), !lines.isEmpty else { return [] }
        var ranges: [ClosedRange<Int>] = []
        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "#![cfg(test)]" { return [1...lines.count] }
            guard let rest = cfgTestRest(trimmed) else { i += 1; continue }
            // The item: the rest of this line, or the next line that isn't an attribute, a comment or blank.
            var item = i
            if rest.isEmpty {
                item = i + 1
                while item < lines.count {
                    let t = lines[item].trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.isEmpty || t.hasPrefix("#[") || t.hasPrefix("//") { item += 1 } else { break }
                }
            }
            guard item < lines.count else { break }
            let itemLine = lines[item], itemText = item == i ? rest : itemLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if itemText.hasSuffix(";") {
                ranges.append((i + 1)...(item + 1)); i = item + 1; continue
            }
            let indent = String(itemLine.prefix { $0 == " " || $0 == "\t" })
            var end = item + 1
            while end < lines.count, trailingTrimmed(lines[end]) != indent + "}" { end += 1 }
            guard end < lines.count else { i += 1; continue }
            ranges.append((i + 1)...(end + 1))
            i = end + 1
        }
        return ranges
    }

    /// Changed files whose content `inlineRanges` reads: Rust files that aren't tests by path.
    public static func inlineCandidates(_ diff: ReviewDiff) -> [String] {
        diff.files.filter { !$0.binary && $0.status != .deleted && $0.path.lowercased().hasSuffix(".rs") && !isTestPath($0.path) }.map(\.path)
    }

    /// What follows a leading `#[cfg(test)]` (or `#[cfg(all(test, …))]`) on its line, or nil.
    private static func cfgTestRest(_ trimmed: String) -> String? {
        for prefix in ["#[cfg(test)]", "#[cfg(all(test,", "#[cfg(all(test)"] where trimmed.hasPrefix(prefix) {
            guard prefix == "#[cfg(test)]" else {
                // The attribute's end: the first "]" after the prefix.
                guard let close = trimmed.range(of: "]", range: trimmed.index(trimmed.startIndex, offsetBy: prefix.count)..<trimmed.endIndex) else { return nil }
                return String(trimmed[close.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            return String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private static func trailingTrimmed(_ line: String) -> String {
        var line = Substring(line)
        while let last = line.last, last == " " || last == "\t" || last == "\r" { line = line.dropLast() }
        return String(line)
    }

    /// The lead's marks for `diff`: by unit number and by changed file's path. Marks
    /// saved with another version name its unit keys; `carried` (as
    /// `ReviewGuides.carried` gives it) maps them to this diff's, and a key it doesn't
    /// map is dropped. Without `carried` the keys are this diff's own.
    public static func resolve(_ marks: [String: Bool]?, diff: ReviewDiff, carried: [String: String]? = nil) -> (units: [Int: Bool], files: [String: Bool]) {
        var units: [Int: Bool] = [:], files: [String: Bool] = [:]
        guard let marks, !marks.isEmpty else { return (units, files) }
        var byKey: [String: Int] = [:]
        for unit in diff.units { byKey[unit.key] = unit.number }
        for (key, test) in marks {
            if key.hasPrefix("file:") { files[String(key.dropFirst(5))] = test; continue }
            let current = carried.map { $0[key] } ?? key
            if let current, let number = byKey[current] { units[number] = test }
        }
        return (units, files)
    }

    /// The marks a new version saves: those of `previous` (the checkout's latest
    /// version) that still apply to `diff`, with its unit keys mapped by `carried`,
    /// then `value`, the save's `test_code` ({"test": [...], "not_test": [...]} of
    /// whole units "U7" or files "file:path"), which adds marks or flips them. Nil
    /// when there are none.
    static func marks(_ value: Any?, diff: ReviewDiff, previous: [String: Bool]?, carried: [String: String]) -> (marks: [String: Bool]?, errors: [String]) {
        var marks: [String: Bool] = [:], errors: [String] = []
        let paths = Set(diff.files.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) })
        for (key, test) in previous ?? [:] {
            if key.hasPrefix("file:") { if paths.contains(String(key.dropFirst(5))) { marks[key] = test } }
            else if let current = carried[key] { marks[current] = test }
        }
        guard let value, !(value is NSNull) else { return (marks.isEmpty ? nil : marks, errors) }
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: ["test", "not_test"]) else {
            return (nil, ["test_code must be {\"test\": [...], \"not_test\": [...]} with whole units (\"U7\") or files (\"file:path\")"])
        }
        var given: [String: Bool] = [:]
        for (field, test) in [("test", true), ("not_test", false)] {
            guard let list = object[field] else { continue }
            guard let entries = list as? [String] else { errors.append("test_code.\(field) must be an array such as [\"U7\", \"file:src/lib.rs\"]"); continue }
            for entry in entries {
                let text = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                var key: String
                if text.lowercased().hasPrefix("file:") {
                    let path = String(text.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                    guard let file = diff.files.first(where: { $0.path == path || $0.oldPath == path }) else {
                        errors.append("test_code: \(text) doesn't name a changed file; use the path ymux_review_diff shows"); continue
                    }
                    key = "file:" + file.path
                } else {
                    switch ReviewGuides.reference(text, diff: diff) {
                    case .failure(let error): errors.append("test_code: " + error.message); continue
                    case .success(let refs):
                        guard let (unit, range) = refs.first, range == nil else { errors.append("test_code: mark whole units (\(text.split(separator: ":").first ?? "")), not line ranges"); continue }
                        key = unit.key
                    }
                }
                if let other = given[key], other != test { errors.append("test_code: \(text) is in both test and not_test"); continue }
                given[key] = test
            }
        }
        for (key, test) in given { marks[key] = test }
        return (marks.isEmpty ? nil : marks, errors)
    }

    /// Splits the diff's changed lines into code and tests. `contents` gives a file's
    /// lines at the diff's new side, for Rust's inline tests; a file it has no lines for
    /// is classified by its path and the marks only.
    public static func split(_ diff: ReviewDiff, contents: (String) -> [String]? = { _ in nil }, units unitMarks: [Int: Bool] = [:], files fileMarks: [String: Bool] = [:]) -> ReviewLineSplit {
        var split = ReviewLineSplit()
        for file in diff.files {
            var counts = ReviewLineSplit.File()
            let fileTest = fileMarks[file.path] ?? fileMarks[file.oldPath ?? ""] ?? (isTestPath(file.path) ? true : nil)
            let ranges = fileTest == nil && !file.binary ? contents(file.path).map { inlineRanges(path: file.path, lines: $0) } ?? [] : []
            func inRange(_ line: Int) -> Bool { ranges.contains { $0.contains(line) } }
            var unitKinds: [Int: (test: Bool, code: Bool)] = [:]
            for (h, hunk) in file.hunks.enumerated() {
                let unit = h < file.hunkUnits.count ? file.hunkUnits[h] : file.units.first
                let whole = unit.flatMap { unitMarks[$0] } ?? fileTest
                var test = 0, code = 0
                if let whole {
                    if whole { counts.test.added += hunk.added.count; counts.test.removed += hunk.removed.count; test = 1 }
                    else { counts.code.added += hunk.added.count; counts.code.removed += hunk.removed.count; code = 1 }
                } else {
                    let removedTest = inRange(hunk.insertionPoint)
                    if removedTest { counts.test.removed += hunk.removed.count } else { counts.code.removed += hunk.removed.count }
                    if !hunk.removed.isEmpty { if removedTest { test = 1 } else { code = 1 } }
                    for k in hunk.added.indices {
                        if inRange(hunk.newStart + k) { counts.test.added += 1; test = 1 } else { counts.code.added += 1; code = 1 }
                    }
                }
                if let unit {
                    let kind = unitKinds[unit] ?? (false, false)
                    unitKinds[unit] = (kind.test || test > 0, kind.code || code > 0)
                }
            }
            // An untracked file's unread lines (#291) go with the file.
            if let lines = file.unloadedLines {
                if (file.units.first.flatMap { unitMarks[$0] } ?? fileTest) == true { counts.test.added += lines } else { counts.code.added += lines }
            }
            split.files.append(counts)
            split.code.added += counts.code.added; split.code.removed += counts.code.removed
            split.test.added += counts.test.added; split.test.removed += counts.test.removed
            for (unit, kind) in unitKinds where kind.test { split.testUnits[unit] = !kind.code }
            // A whole-file unit without lines (binary, a rename without changes) follows the file.
            for unit in file.units where unitKinds[unit] == nil && (unitMarks[unit] ?? fileTest) == true { split.testUnits[unit] = true }
        }
        return split
    }
}

/// Added and removed lines.
public struct ReviewLineCounts: Equatable, Sendable {
    public var added = 0, removed = 0
    public init(added: Int = 0, removed: Int = 0) { self.added = added; self.removed = removed }
    public var isEmpty: Bool { added == 0 && removed == 0 }
    public var text: String { "+\(added) −\(removed)" }
}

/// A diff's changed lines split into code and tests (#448).
public struct ReviewLineSplit: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        public var code = ReviewLineCounts(), test = ReviewLineCounts()
    }
    public var code = ReviewLineCounts(), test = ReviewLineCounts()
    /// Per file, in the diff's order.
    public var files: [File] = []
    /// Units with test lines: true when all of the unit is tests, false when only part.
    public var testUnits: [Int: Bool] = [:]
    public init() {}

    public var total: ReviewLineCounts { ReviewLineCounts(added: code.added + test.added, removed: code.removed + test.removed) }
    public var hasTests: Bool { !test.isEmpty }
    /// What the page shows: "+184 −26" without test changes, else "code +124 −22 · tests +60 −4".
    public var text: String { hasTests ? "code \(code.text) · tests \(test.text)" : total.text }
    /// The full split, for a tooltip.
    public var detail: String {
        let total = self.total
        var text = "\(total.added) added and \(total.removed) removed lines"
        guard hasTests else { return text + ", none of them in tests." }
        text += ": code \(code.text), tests \(test.text)."
        return text
    }
    /// How ymux tells tests from code, for the same tooltip.
    public static let method = "Tests are files in test folders or named like tests (Tests/, test/, __tests__/, *_test.go, *.test.ts, FooTests.swift, …), Rust code under #[cfg(test)], and what the guide's author marked as tests."
    /// A file's counts for a file list: "+12 −3", "+12 −3 · tests" or "+12 −3 (tests +4 −0)".
    public func fileText(_ index: Int) -> String? {
        guard files.indices.contains(index) else { return nil }
        let file = files[index], total = ReviewLineCounts(added: file.code.added + file.test.added, removed: file.code.removed + file.test.removed)
        if file.test.isEmpty { return total.text }
        if file.code.isEmpty { return total.text + " · tests" }
        return total.text + " (tests " + file.test.text + ")"
    }
}
