import Foundation

/// What a remote terminal's sink receives, in order, off the main thread.
public enum TerminalEvent: Sendable, Equatable {
    case output(seq: Int, Data)
    /// The program exited (`status`), the host ended the attachment, or the connection dropped.
    case ended(status: Int?, reason: String)
}

/// Sends a terminal's keys and sizes from any thread, in the order they're sent,
/// without waiting for the host's answers (which the client ignores).
public struct TerminalWriter: Sendable {
    let connection: HostConnection
    public let terminalID: String
    public func input(_ data: Data) {
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + HostAPI.TerminalInput.maximumLength)
            send(HostAPI.Method.terminalInput, "{\"terminalID\":\(Self.quoted(terminalID)),\"data\":\"\(data.subdata(in: offset..<end).base64EncodedString())\"}")
            offset = end
        }
    }
    public func resize(columns: Int, rows: Int) {
        send(.terminalResize, "{\"terminalID\":\(Self.quoted(terminalID)),\"columns\":\(columns),\"rows\":\(rows)}")
    }
    public func detach() { send(.terminalDetach, "{\"terminalID\":\(Self.quoted(terminalID))}") }
    private func send(_ method: HostAPI.Method, _ params: String) {
        connection.send("{\"id\":\"t-\(UUID().uuidString)\",\"method\":\"\(method.rawValue)\",\"params\":\(params)}")
    }
    static func quoted(_ text: String) -> String {
        String(decoding: (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
    }
}

extension HostClient {
    /// Attaches to an agent's terminal (feature `terminals`). Set its sink at once:
    /// output that arrives first is kept for it.
    public func attachTerminal(sessionID: String, columns: Int, rows: Int) async throws -> (HostAPI.TerminalAttached, TerminalWriter) {
        let attached: HostAPI.TerminalAttached = try await call(.terminalAttach, HostAPI.TerminalAttach(sessionID: sessionID, columns: columns, rows: rows))
        guard let connection else { throw ClientError.disconnected }
        return (attached, TerminalWriter(connection: connection, terminalID: attached.terminalID))
    }
    /// Where a terminal's events go; nil stops them. Events kept before it was set come first.
    public func setTerminalSink(_ terminalID: String, _ sink: (@Sendable (TerminalEvent) -> Void)?) {
        terminalSinks[terminalID] = sink
        let early = terminalEarly.removeValue(forKey: terminalID) ?? []
        if let sink { for event in early { sink(event) } }
    }

    /// Handles a terminal event; false for any other event.
    func terminalEvent(_ event: String, _ data: Data) -> Bool {
        switch HostAPI.Event(rawValue: event) {
        case .terminalOutput:
            guard let output = try? decoder.decode(HostEventEnvelope<HostAPI.TerminalOutput>.self, from: data).params else { return true }
            deliver(output.terminalID, .output(seq: output.seq, output.data))
        case .terminalEnded:
            guard let ended = try? decoder.decode(HostEventEnvelope<HostAPI.TerminalEnded>.self, from: data).params else { return true }
            deliver(ended.terminalID, .ended(status: ended.status, reason: ended.reason))
            terminalSinks[ended.terminalID] = nil
        default: return false
        }
        return true
    }
    private func deliver(_ id: String, _ event: TerminalEvent) {
        if let sink = terminalSinks[id] { sink(event); return }
        // Before the sink: keep a little (the attach response and its first output race).
        var early = terminalEarly[id] ?? []
        if early.count < 256 { early.append(event) }
        terminalEarly[id] = early
        if terminalEarly.count > 64 { terminalEarly.removeValue(forKey: terminalEarly.keys.first!) }
    }
    func terminalsDisconnected() {
        let sinks = terminalSinks; terminalSinks = [:]; terminalEarly = [:]
        for sink in sinks.values { sink(.ended(status: nil, reason: "disconnected")) }
    }
}
