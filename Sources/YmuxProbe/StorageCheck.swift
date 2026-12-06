import Foundation
import YmuxCore

/// `--storage-check DIR`: converts a copy of a store to per-row storage and
/// checks it reads back as the original workspace, then times an incremental
/// save (#121). Run it on a `.backup` copy, never on live data.
func storageCheck() throws {
    guard let i = CommandLine.arguments.firstIndex(of: "--storage-check"), CommandLine.arguments.indices.contains(i + 1) else { throw YmuxError.message("--storage-check DIR") }
    let url = URL(fileURLWithPath: CommandLine.arguments[i + 1]).appendingPathComponent("ymux.sqlite")
    let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
    let original = try Store.readOnlySnapshot(url)
    var clock = Date()
    let store = try Store(url: url)
    var state = try store.load()
    print(String(format: "PASS opened in %.0f ms: %d sessions, %d goals, %d tool results", Date().timeIntervalSince(clock) * 1000, state.sessions.count, state.goals?.count ?? 0, state.toolResults.count))
    guard try encoder.encode(state) == encoder.encode(original) else { throw YmuxError.message("FAIL loaded workspace differs from the original") }
    guard try encoder.encode(Store.readOnlySnapshot(url)) == encoder.encode(original) else { throw YmuxError.message("FAIL rows on disk differ from the original") }
    print("PASS rows read back identical to the original workspace")
    let problems = state.violations()
    print(problems.isEmpty ? "PASS workspace invariants hold" : "INFO \(problems.count) invariant violations:\n  " + problems.prefix(20).joined(separator: "\n  "))
    for round in 0..<3 {
        state.toolResults["storage-check-\(round)"] = "done"
        clock = Date(); try store.save(state, event: "storage.check")
        print(String(format: "PASS save %d: %.1f ms, %d rows written", round, Date().timeIntervalSince(clock) * 1000, store.lastSaveWrites))
    }
    guard try encoder.encode(Store.readOnlySnapshot(url)) == encoder.encode(state) else { throw YmuxError.message("FAIL saved rows differ from memory") }
    print("PASS incremental saves read back identical")
    clock = Date(); let whole = try JSONEncoder().encode(state)
    print(String(format: "INFO encoding the whole workspace, as every save did before: %.1f ms, %d bytes", Date().timeIntervalSince(clock) * 1000, whole.count))
}
