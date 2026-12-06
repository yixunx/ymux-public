import Foundation
import Darwin
import YmuxCore

extension Probe {
    @MainActor static func drainProbe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ymux-drain-" + UUID().uuidString)
        let projects = root.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("scratch"), withIntermediateDirectories: true)
        let c = try Coordinator(directory: root.appendingPathComponent("data"))
        c.state.settings.projectRoot = projects.path; c.discoverProjects(); try await c.connect()
        print("DRAIN PROBE \(root.path)")
        defer { c.stopMaintenance(); c.client.disconnect(); try? c.host.stopOwned() }
        let work = projects.appendingPathComponent("scratch").path
        // A pending tool call keeps the host draining. This fixture is an older conversation,
        // the only kind that still has a call that stays pending.
        Coordinator.probeExtraTools = [Coordinator.legacyWaitTool]
        let sid = try await c.createSession(projectID: work, title: "Drain fixture", workspace: work, manager: false, readOnly: true)
        try await c.send(sid, text: "Private integration check. Call ymux_wait_for_updates with timeout_seconds 45 exactly once, then reply DRAIN_FIXTURE_DONE. Do not use other tools.")
        try await awaitCondition("fixture waiting", timeout: 90) { c.waitingSessionIDs.contains(sid) }
        guard let record = c.host.record else { throw YmuxError.message("Missing private host record") }
        print("Fixture waiting; signalling only private host PID \(record.pid)")
        guard kill(record.pid, SIGINT) == 0 else { throw YmuxError.message("Cannot signal private fixture") }
        try await Task.sleep(nanoseconds: 300_000_000)
        let threadID = c.state.sessions[0].threadID, receipts = c.state.receipts.count
        do { try await c.prepareTerminal(sid); throw YmuxError.message("Unexpected terminal readiness during drain") }
        catch CodexRPCError.serverDraining { print("PASS exact draining error caught before terminal launch") }
        guard c.hostDraining, c.client.connected, !c.canStartWork else { throw YmuxError.message("Draining host advertised as ready") }
        c.startMaintenance()
        try await c.connect()
        try await Task.sleep(nanoseconds: 2_500_000_000)
        guard c.host.record?.instanceID == record.instanceID, c.host.isRunning, c.waitingSessionIDs.contains(sid) else { throw YmuxError.message("Reconnection disturbed existing work or replaced a live host") }
        print("PASS current transport/wait preserved; reconnect did not replace or signal the live host")
        try await c.interrupt(sid) // Explicit fixture action; automatic recovery never interrupts.
        try await awaitCondition("automatic drain recovery", timeout: 60) {
            c.canStartWork && c.host.record?.instanceID != record.instanceID && c.state.sessions[0].activity == "Idle"
        }
        guard c.state.sessions[0].threadID == threadID, c.state.receipts.filter({ $0.operation == "turn/start" }).count == receipts else { throw YmuxError.message("Recovery lost conversation or replayed work") }
        try await c.prepareTerminal(sid)
        guard c.host.record?.pid != record.pid else { throw YmuxError.message("Host did not renew") }
        print("PASS automatic new host and terminal preflight restore the same conversation without replay")
        try await c.send(sid, text: "Reply DRAIN_RECOVERED only. No tools.")
        try await waitFor("DRAIN_RECOVERED", sessionID: sid, coordinator: c)
        try c.persist("probe.drain_recovered")
        print("PASS explicit follow-up works in restored conversation")
        c.stopMaintenance(); c.client.disconnect(); try c.host.stopOwned()
        for _ in 0..<100 {
            if (try? c.host.clearStoppedRecord()) != nil { print("DRAIN PROBE PASS \(root.path)"); return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw YmuxError.message("Private replacement host did not exit; record retained for cleanup")
    }
}
