import Foundation
import YmuxProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// One program running on a pseudo-terminal, as a headless host runs Claude Code.
///
/// It's started with `posix_spawn` in a new session whose fds 0–2 are the terminal's
/// secondary end (`forkpty` would run Swift code after `fork` in a threaded process).
/// Output is read on the process's own queue into a `TerminalStream`, which keeps the
/// terminal modes and a text tail, and goes to any attached viewers. All other state
/// is confined to that queue; the methods may be called from any thread.
public final class PTYProcess: @unchecked Sendable {
    public let pid: pid_t
    let primary: Int32
    private let queue: DispatchQueue
    private var source: DispatchSourceRead?
    private var stream: TerminalStream
    private let tracksEditor: Bool
    // Reading the editor must never wait behind a long paste on the PTY queue.
    private let gridLock = NSLock()
    private var visible: AgyTerminalGrid?
    func activeScreen() -> String? { gridLock.withLock { visible }?.text }
    private var appearance: HostAPI.TerminalAppearance?
    private var appearanceOutput = TerminalAppearanceFilter()
    private var viewers: [UUID: @Sendable (Data) -> Void] = [:]
    private var exitStatus: UInt32??
    private var exitHandlers: [@Sendable (UInt32?) -> Void] = []
    private var closed = false
    /// When the terminal's fd may be closed: only after its read source's cancellation has
    /// finished (libdispatch's rule), and only once the process is done with it (#429).
    private let primaryClosing = PrimaryClosing()
    private final class PrimaryClosing: @unchecked Sendable { var cancelled = false, wanted = false }
    private var size: (columns: Int, rows: Int)

    /// Starts `plan` on a new terminal of the plan's size.
    public init(_ plan: LaunchPlan, tailLimit: Int = 64 * 1024, tracksEditor: Bool = false, appearance: HostAPI.TerminalAppearance? = nil) throws {
        // Close-on-exec from the start on Linux: a program another thread spawns in between
        // would otherwise inherit it, and with it keep the terminal and its epoll entry alive (#429).
        #if os(Linux)
        let primary = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC)
        #else
        let primary = posix_openpt(O_RDWR | O_NOCTTY)
        #endif
        guard primary >= 0, grantpt(primary) == 0, unlockpt(primary) == 0, let name = Self.secondaryName(primary) else {
            if primary >= 0 { close(primary) }
            throw YmuxError.message("Can't open a terminal: \(String(cString: strerror(errno)))")
        }
        _ = fcntl(primary, F_SETFD, FD_CLOEXEC)
        // Holding the secondary side open while setting the size makes it stick: on macOS a
        // size set before anything opened that side is reset when the program opens it.
        let secondary = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC)
        defer { if secondary >= 0 { close(secondary) } }
        var size = winsize(ws_row: UInt16(clamping: plan.rows), ws_col: UInt16(clamping: plan.columns), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(secondary >= 0 ? secondary : primary, UInt(TIOCSWINSZ), &size)
        var pid: pid_t = 0
        let status = Self.spawn(&pid, plan: plan, terminal: name)
        guard status == 0 else { close(primary); throw YmuxError.message("Can't start \(plan.arguments.first ?? "the program"): \(String(cString: strerror(status)))") }
        self.pid = pid; self.primary = primary
        queue = DispatchQueue(label: "ymux.pty.\(pid)")
        stream = TerminalStream(tailLimit: tailLimit)
        self.tracksEditor = tracksEditor
        if tracksEditor { stream.grid = AgyTerminalGrid(columns: plan.columns, rows: plan.rows) }
        self.appearance = appearance
        self.size = (plan.columns, plan.rows)
        _ = fcntl(primary, F_SETFL, fcntl(primary, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: primary, queue: queue)
        source.setEventHandler { [weak self] in self?.drain() }
        // The source is cancelled at the end of the output (drain) or by finish, whichever comes
        // first; the fd is closed once both have happened. Closing it while libdispatch still
        // has it registered breaks its epoll bookkeeping: a later event for it can reach freed memory.
        let closing = primaryClosing
        source.setCancelHandler {
            closing.cancelled = true
            if closing.wanted { close(primary) }
        }
        self.source = source
        source.resume()
        // waitpid blocks, so it gets a thread of its own.
        Thread.detachNewThread { [weak self, pid] in
            var raw: Int32 = 0
            while waitpid(pid, &raw, 0) < 0 && errno == EINTR {}
            let code: UInt32? = Self.exitCode(raw)
            self?.queue.async { self?.exited(code) }
        }
    }

    private static let nameLock = NSLock()
    private static func secondaryName(_ fd: Int32) -> String? {
        nameLock.withLock { ptsname(fd).map { String(cString: $0) } }
    }
    /// The exit status, or 128 + the signal that ended it.
    private static func exitCode(_ raw: Int32) -> UInt32? {
        let low = raw & 0x7F
        if low == 0 { return UInt32((raw >> 8) & 0xFF) }
        if low != 0x7F { return UInt32(128 + low) }
        return nil
    }

    private static func spawn(_ pid: inout pid_t, plan: LaunchPlan, terminal: String) -> Int32 {
        let argv = plan.arguments.map { strdup($0) } + [nil]
        let envp = plan.effectiveEnvironment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for p in argv + envp { free(p) } }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        #else
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions); defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes = posix_spawnattr_t()
        posix_spawnattr_init(&attributes); defer { posix_spawnattr_destroy(&attributes) }
        #endif
        // A new session, so the terminal opened as fd 0 becomes its controlling terminal
        // (where the system does that on open) and signals reach its whole process group.
        posix_spawn_file_actions_addopen(&actions, 0, terminal, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none); sigfillset(&all)
        posix_spawnattr_setsigmask(&attributes, &none); posix_spawnattr_setsigdefault(&attributes, &all)
        #if canImport(Darwin)
        _ = posix_spawn_file_actions_addchdir_np(&actions, plan.workingDirectory)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        #else
        guard LinuxSpawn.addChdir(&actions, plan.workingDirectory), LinuxSpawn.addCloseFrom(&actions, 3) else { return ENOSYS }
        posix_spawnattr_setflags(&attributes, Int16(LinuxSpawn.setsid | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        #endif
        return posix_spawn(&pid, plan.arguments[0], &actions, &attributes, argv, envp)
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = read(primary, &buffer, buffer.count)
            if n > 0 {
                let bytes = buffer[0..<n]
                stream.feed(bytes)
                if tracksEditor { gridLock.withLock { visible = stream.grid } }
                var data = Data(bytes)
                if let appearance {
                    let filtered = appearanceOutput.output(data, appearance: appearance)
                    data = filtered.data
                    writeNow(filtered.reply)
                }
                if !data.isEmpty { for viewer in viewers.values { viewer(data) } }
                continue
            }
            // EIO once the program and its children closed the terminal (Linux), 0 on macOS.
            if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) { source?.cancel(); source = nil }
            return
        }
    }

    private func exited(_ code: UInt32?) {
        drain()
        exitStatus = .some(code)
        let handlers = exitHandlers; exitHandlers = []
        for handler in handlers { handler(code) }
        finish()
    }
    private func finish() {
        guard !closed else { return }
        closed = true
        pendingInput = Data()
        primaryClosing.wanted = true
        if let source { source.cancel(); self.source = nil }
        else if primaryClosing.cancelled { close(primary) }
        viewers = [:]
    }

    /// Calls `handler` once the program has exited (at once if it has), with its status.
    public func onExit(_ handler: @escaping @Sendable (UInt32?) -> Void) {
        queue.async { [self] in
            if let status = exitStatus { handler(status) } else { exitHandlers.append(handler) }
        }
    }
    public var hasExited: Bool { queue.sync { exitStatus != nil } }
    /// The last output as text.
    public func text(characters: Int = 4000) -> String { queue.sync { stream.text(characters: characters) } }
    /// Escape sequences that put a fresh terminal into the program's current modes.
    public var modePrelude: String {
        queue.sync { appearance == nil ? stream.modePrelude : stream.modePrelude.replacingOccurrences(of: "\u{1B}[?2031h", with: "") }
    }
    /// Changes all running Claude terminals, even when no viewer is attached. Claude
    /// subscribes with mode 2031 and re-queries OSC 11 on a push; no text is typed at a prompt.
    public func setAppearance(_ next: HostAPI.TerminalAppearance) {
        queue.async { [self] in
            guard appearance != next else { return }
            let first = appearance == nil
            appearance = next
            // A viewer attached before synchronization may still be subscribed. Stop its
            // pushes: the host now owns notifications for every viewer of this Claude PTY.
            if first { for viewer in viewers.values { viewer(Data("\u{1B}[?2031l".utf8)) } }
            // Claude's theme listener accepts these reports even when its initial
            // capability probe ran without a viewer and never enabled mode 2031.
            writeNow(next.report)
        }
    }
    public var modes: TerminalStream { queue.sync { stream } }

    /// Types into the program.
    public func write(_ data: Data) {
        queue.async { [self] in
            guard !closed else { return }
            writeNow(data)
        }
    }
    // A full PTY (e.g. a long lead prompt while the TUI initializes) mustn't
    // block output, viewer attach, resize or exit on this same serial queue.
    // Keep the remaining bytes ahead of later input, including the submit CR.
    private var pendingInput = Data()
    private func writeNow(_ data: Data) {
        guard !closed, !data.isEmpty else { return }
        let idle = pendingInput.isEmpty
        pendingInput.append(data)
        if idle { flushInput() }
    }
    private func flushInput(retryMS: Int = 2) {
        guard !closed else { return }
        while !pendingInput.isEmpty {
            let n = pendingInput.withUnsafeBytes { Glibc_or_Darwin_write(primary, $0.baseAddress!, $0.count) }
            if n > 0 { pendingInput.removeFirst(n); continue }
            if n < 0 && errno == EINTR { continue }
            if n < 0 && errno == EAGAIN {
                queue.asyncAfter(deadline: .now() + .milliseconds(retryMS)) { [weak self] in
                    self?.flushInput(retryMS: min(100, retryMS * 2))
                }
                return
            }
            pendingInput = Data()
        }
    }
    /// Changes the terminal's size; the program gets SIGWINCH and redraws.
    public func resize(columns: Int, rows: Int) {
        queue.sync {
            guard !closed else { return }
            var ws = winsize(ws_row: UInt16(clamping: rows), ws_col: UInt16(clamping: columns), ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(primary, UInt(TIOCSWINSZ), &ws)
            if tracksEditor, size != (columns, rows) {
                stream.grid = AgyTerminalGrid(columns: columns, rows: rows)
                gridLock.withLock { visible = nil }
            }
            size = (columns, rows)
            // The kernel signals the terminal's foreground group when it's the controlling
            // terminal; signal the group anyway, in case it isn't.
            kill(-pid, SIGWINCH)
        }
    }
    /// The terminal's size as last set.
    public var terminalSize: (columns: Int, rows: Int) { queue.sync { size } }
    /// Starts sending output to `viewer`, from now on. Returns its ID for `detach`.
    @discardableResult public func attach(_ viewer: @escaping @Sendable (Data) -> Void) -> UUID {
        let id = UUID()
        queue.sync { if !closed { viewers[id] = viewer } }
        return id
    }
    public func detach(_ viewer: UUID) { queue.sync { _ = viewers.removeValue(forKey: viewer) } }

    /// Hangs up the terminal, as closing its window does, and lets the program end by itself.
    /// Its output is read until it has, so that it can't block on a full terminal.
    public func hangUp() {
        onExit { _ in withExtendedLifetime(self) {} }
        kill(-pid, SIGHUP)
    }
    /// Ends the program: SIGHUP and SIGTERM to its process group, SIGKILL after `grace`.
    public func terminate(grace: TimeInterval = 2) {
        kill(-pid, SIGHUP); kill(-pid, SIGTERM)
        queue.asyncAfter(deadline: .now() + grace) { [self] in
            if exitStatus == nil { kill(-pid, SIGKILL) }
        }
    }
}

private func Glibc_or_Darwin_write(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
    Darwin.write(fd, buffer, count)
    #else
    posixWrite(fd, buffer, count)
    #endif
}

/// The headless `TerminalBackend`: each session's process runs on a `PTYProcess`.
/// It needs no window, so `ymuxd` (step 6) can run Claude agents with nobody watching.
@MainActor public final class PTYTerminalBackend: TerminalBackend {
    public private(set) weak var model: Coordinator?
    private var processes: [String: PTYProcess] = [:]
    private var starting: [String: UUID] = [:]
    public var columns = 120, rows = 40
    /// Last viewing Mac's background, kept in memory until ymuxd restarts (#337).
    public private(set) var appearance: HostAPI.TerminalAppearance?
    public func setAppearance(_ next: HostAPI.TerminalAppearance) {
        guard next != appearance else { return }
        appearance = next
        for session in model?.state.sessions ?? [] where session.provider.terminalHosted { processes[session.id]?.setAppearance(next) }
    }

    public init(model: Coordinator) { self.model = model }

    public func launch(_ session: Session, plan: @escaping @MainActor () async throws -> LaunchPlan) async throws {
        let id = session.id
        guard !isRunning(id) else { return }
        let ticket = UUID(); starting[id] = ticket
        defer { if starting[id] == ticket { starting[id] = nil } }
        var launch = try await plan()
        // `stop` came while the plan was made, for example while it waited for an earlier process.
        guard starting[id] == ticket else { throw YmuxError.message("\(session.title)'s terminal was stopped while it was starting") }
        launch.columns = columns; launch.rows = rows
        if session.provider.terminalHosted, let appearance { launch.setting.append(("COLORFGBG", appearance.colorFGBG)) }
        try start(id, launch, tracksEditor: session.provider == .agy, appearance: session.provider.terminalHosted ? appearance : nil)
    }
    /// Starts Codex's TUI for a Codex session, as a client of this host's Codex, so a
    /// remote viewer can attach to it (the Mac does this in a Ghostty surface).
    public func launchCodexTerminal(_ session: Session) async throws {
        let id = session.id
        guard let model, !isRunning(id) else { return }
        let ticket = UUID(); starting[id] = ticket
        defer { if starting[id] == ticket { starting[id] = nil } }
        try await model.prepareTerminal(id)
        let command = try model.embeddedTerminalCommand(id)
        let environment = await model.loadTerminalEnvironment()
        try start(id, LaunchPlan(arguments: ["/bin/sh", "-c", "exec " + command], workingDirectory: session.workspace, environment: environment,
                                 setting: [("TERM", "xterm-256color"), ("COLORTERM", "truecolor")], columns: columns, rows: rows))
    }
    private func start(_ id: String, _ launch: LaunchPlan, tracksEditor: Bool = false, appearance: HostAPI.TerminalAppearance? = nil) throws {
        guard processes[id] == nil else { return }
        let process = try PTYProcess(launch, tracksEditor: tracksEditor, appearance: appearance)
        processes[id] = process
        if let record = launch.processRecord { AgentProcess.record(process.pid, prefix: record) }
        process.onExit { [weak self, weak process] status in
            Task { @MainActor in
                guard let self, let process, self.processes[id] === process else { return }
                self.processes[id] = nil
                self.model?.terminalEnded(id, exit: TerminalExit(status: status, output: process.text()))
            }
        }
        model?.terminalStarted(id)
    }
    public func isRunning(_ id: String) -> Bool { processes[id] != nil || starting[id] != nil }
    public func screenText(_ id: String) -> String? { processes[id]?.text() }
    public func activeScreenText(_ id: String) -> String? { processes[id]?.activeScreen() }
    public func writeAgyInput(_ id: String, text: String) throws {
        guard let process = processes[id] else { throw ClaudeRefused(message: "Antigravity's terminal is closed.") }
        process.write(Data(text.utf8))
    }
    public func stop(_ id: String) {
        starting[id] = nil
        let process = processes.removeValue(forKey: id)
        model?.terminalEnded(id, exit: nil)
        process?.terminate()
    }
    public func hangUp(_ id: String) {
        starting[id] = nil
        let process = processes.removeValue(forKey: id)
        model?.terminalEnded(id, exit: nil)
        process?.hangUp()
    }
    public func stopAll() { for id in Set(processes.keys).union(starting.keys) { stop(id) } }

    // For step 6's attach, and for tests.
    public func process(_ id: String) -> PTYProcess? { processes[id] }
}
