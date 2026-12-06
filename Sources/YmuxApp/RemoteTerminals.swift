import AppKit
import Darwin
import YmuxCore
import YmuxProtocol
import YmuxMac

/// A remote agent's terminal in the app's usual Ghostty surface (step 6c).
///
/// A Ghostty surface always runs a local program on its own pseudo-terminal, so the
/// surface runs `nc -U` on a private Unix socket, with the terminal in raw mode: what
/// the app writes to the socket is the program's output, and what the user types comes
/// back from it. `RemoteTerminalBridge` holds that socket. Bytes go between it and the
/// host's connection on the bridge's queue and the `HostClient` actor, never through
/// the main thread; Ghostty parses and draws them on its own threads, as for a local
/// terminal. The main thread only opens, sizes and closes terminals.
@MainActor final class RemoteTerminal {
    let host: RemoteHost
    let sessionID: String
    let view: EmbeddedTerminalView
    private let bridge: RemoteTerminalBridge
    private var writer: TerminalWriter?
    private var attaching = false
    private(set) var problem: String?
    var onChange: (() -> Void)?

    init(host: RemoteHost, session: Session) throws {
        self.host = host; sessionID = session.id
        bridge = try RemoteTerminalBridge()
        let script = "#!/bin/zsh -f\nstty raw -echo 2>/dev/null\nexec /usr/bin/nc -U " + CodexHost.quote(bridge.path) + "\n"
        let file = bridge.directory.appendingPathComponent(bridge.name + ".command")
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        view = try EmbeddedTerminalView(command: "/bin/zsh -f " + CodexHost.quote(file.path), cwd: NSHomeDirectory(), provider: session.provider)
        view.canType = { [weak view] in view?.window != nil && view?.ended == false }
        view.onGridSize = { [weak self] columns, rows in self?.sized(columns: columns, rows: rows) }
        view.onExit = { [weak self] _ in self?.ended("The terminal closed") }
    }

    /// Attaches once the surface knows its size; later sizes go to the host as resizes.
    private func sized(columns: Int, rows: Int) {
        if let writer { writer.resize(columns: columns, rows: rows); return }
        guard !attaching else { return }
        attaching = true
        let client = host.client, bridge = bridge, sessionID = sessionID
        Task { [weak self] in
            do {
                let (attached, writer) = try await client.attachTerminal(sessionID: sessionID, columns: columns, rows: rows)
                bridge.write(Data(attached.prelude.utf8))
                bridge.onInput = { data in writer.input(data) }
                await client.setTerminalSink(attached.terminalID) { [weak self] event in
                    switch event {
                    case .output(_, let data): bridge.write(data)
                    case .ended(let status, let reason):
                        let text = reason == "exited" ? "The agent's process exited" + (status.map { " (\($0))" } ?? "") : reason == "disconnected" ? "The host disconnected" : "The host closed this terminal"
                        bridge.write(Data("\r\n\u{1B}[2m[\(text)]\u{1B}[0m\r\n".utf8))
                        Task { @MainActor in self?.ended(text) }
                    }
                }
                guard let self else { writer.detach(); return }
                self.writer = writer; self.attaching = false
                // The surface may have changed size while attaching.
                let grid = self.view.gridSize
                if grid.columns != columns || grid.rows != rows { writer.resize(columns: grid.columns, rows: grid.rows) }
            } catch {
                bridge.write(Data("\r\n[Couldn't attach: \(error.localizedDescription)]\r\n".utf8))
                self?.attaching = false
                self?.ended("Couldn't attach: \(error.localizedDescription)")
            }
        }
    }
    private func ended(_ text: String) {
        guard problem == nil else { return }
        problem = text; writer = nil; onChange?()
    }
    /// Detaches: the program keeps running on the host.
    func close() {
        if let writer { writer.detach(); let client = host.client, id = writer.terminalID; Task { await client.setTerminalSink(id, nil) } }
        writer = nil
        bridge.close()
        view.close()
    }
}

/// One remote terminal per agent, while its panel shows it. Switching goals closes the
/// terminals the new page doesn't show (detaching; the agents keep running), and
/// showing one again attaches anew: the host redraws it.
@MainActor final class RemoteTerminals: ObservableObject {
    static let shared = RemoteTerminals()
    @Published private(set) var terminals: [String: RemoteTerminal] = [:]
    @Published private(set) var errors: [String: String] = [:]
    static func key(_ host: RemoteHost, _ sessionID: String) -> String { host.config.id + "/" + sessionID }

    func terminal(_ host: RemoteHost, _ session: Session) -> RemoteTerminal? {
        let key = Self.key(host, session.id)
        if let existing = terminals[key], existing.problem == nil { return existing }
        return nil
    }
    func open(_ host: RemoteHost, _ session: Session) {
        let key = Self.key(host, session.id)
        if let existing = terminals[key] {
            guard existing.problem != nil else { return }
            existing.close(); terminals[key] = nil
        }
        do {
            let terminal = try RemoteTerminal(host: host, session: session)
            terminal.onChange = { [weak self] in self?.objectWillChange.send() }
            terminals[key] = terminal; errors[key] = nil
        } catch { errors[key] = error.localizedDescription }
    }
    /// Closes every terminal but `keep`'s.
    func closeAll(except keep: String? = nil) {
        for (key, terminal) in terminals where key != keep { terminal.close(); terminals[key] = nil }
    }
}

