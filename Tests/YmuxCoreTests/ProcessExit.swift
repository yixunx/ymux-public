import Foundation

extension Process {
    /// Runs the process and returns a wait for its exit. Tests use it instead of
    /// `waitUntilExit()`, which on macOS waits on the calling thread's run loop: from the
    /// main actor it came back about 70 ms after the process had ended, which made a review
    /// test's git fixture take most of a second (#299). Read a pipe before waiting, as before.
    func start() throws -> ProcessExit {
        let exit = ProcessExit()
        terminationHandler = { _ in exit.ended.signal() }
        try run()
        return exit
    }
}

/// The end of a process started with `Process.start()`.
final class ProcessExit: @unchecked Sendable {
    fileprivate let ended = DispatchSemaphore(value: 0)
    func wait() { ended.wait() }
}
