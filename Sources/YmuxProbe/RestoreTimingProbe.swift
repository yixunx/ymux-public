import Foundation
import YmuxCore

extension Probe {
    /// Times session restoration after a restart against a private Codex host (#127).
    /// `--restore-timing setup <count>` gives each new session one short turn;
    /// `--restore-timing measure <root> <concurrency>` restarts and times the restore.
    /// Each run is its own process because a coordinator holds the data lock until exit.
    @MainActor static func restoreTimingProbe() async throws {
        let flag = CommandLine.arguments.firstIndex(of: "--restore-timing")!
        let args = Array(CommandLine.arguments.dropFirst(flag + 1))
        if args.first == "measure", args.count == 3, let concurrency = Int(args[2]) {
            return try await measureRestore(root: URL(fileURLWithPath: args[1]), concurrency: concurrency)
        }
        let count = args.count > 1 ? Int(args[1]) ?? 10 : 10
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-restore-timing-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("scratch"), withIntermediateDirectories: true)
        let data = root.appendingPathComponent("data")
        print("RESTORE TIMING \(root.path)")
        var threads: [String: String] = [:]
        do {
            let c = try Coordinator(directory: data)
            c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
            await c.refreshModelCatalog()
            let codex = c.availableModelChoices.filter { $0.provider == .codex }
            let choice = codex.first { $0.model.contains("luna") && $0.effort == "low" } ?? codex.first { $0.effort == "low" } ?? codex.first
            print("model=\(choice?.label ?? "default")")
            let work = projects.appendingPathComponent("scratch").path
            var ids: [String] = []
            for n in 1...count {
                let sid = try await c.createSession(projectID: work, title: "Restore \(n)", workspace: work, manager: false, readOnly: true, modelChoice: choice)
                try await c.send(sid, text: "Private integration check. Reply RESTORE_OK only. No tools.")
                ids.append(sid)
            }
            try await awaitCondition("all turns complete", timeout: 300) { ids.allSatisfy { id in c.state.sessions.first { $0.id == id }.map { $0.activeTurn == nil && $0.activity == "Idle" } ?? false } }
            for s in c.state.sessions { threads[s.id] = s.threadID }
            try c.persist("probe.restore_timing")
            c.client.disconnect(); try c.host.stopOwned()
            for _ in 0..<100 where (try? c.host.clearStoppedRecord()) == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        try jsonText(threads).write(to: root.appendingPathComponent("threads.json"), atomically: true, encoding: .utf8)
        print("RESTORE TIMING SETUP DONE \(root.path)")
    }
    @MainActor static func measureRestore(root: URL, concurrency: Int) async throws {
        let threads = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("threads.json"))) as? [String: String] ?? [:]
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.restoreConcurrency = concurrency
        c.state.settings.projectRoot = root.appendingPathComponent("projects").path; c.discoverProjects()
        var coldThreads: [String] = []
        if ProcessInfo.processInfo.environment["YMUX_RESTORE_COLD"] != nil {
            // Skip ymux's own restore so the threads are still cold for raw calls below.
            coldThreads = c.state.sessions.map(\.threadID)
            for i in c.state.sessions.indices { c.state.sessions[i].threadID = "" }
        }
        let started = Date()
        var restoreStarted: Date?
        let watch = c.$sessionRestoration.sink { if $0 != nil, restoreStarted == nil { restoreStarted = Date() } }
        try await c.connect()
        watch.cancel()
        let elapsed = Date().timeIntervalSince(started)
        let hostTime = (restoreStarted ?? Date()).timeIntervalSince(started)
        print(String(format: "host=%.2fs sessions=%.2fs", hostTime, elapsed - hostTime))
        let idle = c.state.sessions.filter { $0.activity == "Idle" }.count
        let same = c.state.sessions.allSatisfy { threads[$0.id] == $0.threadID }
        print(String(format: "concurrency=%d sessions=%d restore=%.2fs idle=%d sameThreads=%@ connection=%@", concurrency, c.state.sessions.count, elapsed, idle, same ? "yes" : "NO", c.connection))
        if !coldThreads.isEmpty {
            let t = Date()
            if ProcessInfo.processInfo.environment["YMUX_RESTORE_COLD"] == "sequential" {
                for id in coldThreads { _ = try await c.client.call("thread/resume", ["threadId": id], timeout: 120) }
            } else {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for id in coldThreads { group.addTask { @MainActor in _ = try await c.client.call("thread/resume", ["threadId": id], timeout: 120) } }
                    try await group.waitForAll()
                }
            }
            print(String(format: "cold %@=%.2fs", ProcessInfo.processInfo.environment["YMUX_RESTORE_COLD"]!, Date().timeIntervalSince(t)))
        }
        if ProcessInfo.processInfo.environment["YMUX_RESTORE_RPC"] != nil {
            // Raw resume calls on the now-loaded threads, one at a time and all at once.
            let ids = c.state.sessions.map(\.threadID)
            var t = Date()
            for id in ids { _ = try await c.client.call("thread/resume", ["threadId": id], timeout: 120) }
            print(String(format: "rpc sequential=%.2fs", Date().timeIntervalSince(t)))
            t = Date()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for id in ids { group.addTask { @MainActor in _ = try await c.client.call("thread/resume", ["threadId": id], timeout: 120) } }
                try await group.waitForAll()
            }
            print(String(format: "rpc concurrent=%.2fs", Date().timeIntervalSince(t)))
        }
        c.client.disconnect(); try c.host.stopOwned()
        for _ in 0..<100 where (try? c.host.clearStoppedRecord()) == nil { try await Task.sleep(nanoseconds: 100_000_000) }
    }
}
