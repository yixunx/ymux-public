import Foundation

extension Coordinator {
    /// ymuxd's stop on SIGTERM, SIGINT or SIGHUP, once it has stopped listening: the Mac
    /// app's quit without its questions. The order matters: Codex turns are interrupted
    /// while the Codex host still runs (ymuxd starts it with SIGTERM blocked, so a shutdown
    /// that signals every process doesn't stop it first), the quit is recorded and saved,
    /// the terminals stop (`stopTerminals`), and only then does ymuxd stop the Codex host
    /// itself (`CodexHost.stop`: SIGINT, then SIGHUP after `hostGrace`, then SIGKILL). docs/ymuxd.md,
    /// "Stopping and starting".
    public func shutdownForServer(interruptTimeout: TimeInterval = 3, hostGrace: TimeInterval = 3,
                                  stopTerminals: () async -> Void, log: (String) -> Void) async {
        stopMaintenance()
        // Also with no agent at work: a Codex subagent may outlive its agent's turn (#462).
        if client.connected {
            do { try await interruptForQuit(timeout: interruptTimeout) } catch { log("interrupting Codex turns: \(error.localizedDescription)") }
        }
        do { try recordQuit() } catch { log("recording the quit: \(error.localizedDescription)") }
        flushSaves()
        await stopTerminals()
        client.disconnect()
        switch await host.stop(grace: hostGrace) {
        case .notRunning: break
        case .exited: log("the Codex host stopped")
        case .hungUp: log("the Codex host didn't stop within \(Int(hostGrace)) seconds of SIGINT; it stopped on SIGHUP")
        case .killed: log("the Codex host didn't stop on SIGINT or SIGHUP; killed it")
        case .stillRunning(let reason): log("stopping the Codex host: \(reason)")
        }
        flushSaves()
    }
}
