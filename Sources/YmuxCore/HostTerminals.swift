import Foundation
import YmuxProtocol

/// The host side of remote terminals (HostTerminal.swift, docs/host-api.md "Terminals").
///
/// Each attachment is one client connection viewing one agent's `PTYProcess`. The
/// process's output reaches the attachment on the process's queue, is batched on the
/// attachment's own queue (`batchDelay`, at most `TerminalOutput.maximumLength` an
/// event) and goes straight to the connection's outbox: none of it passes through the
/// main actor, so a terminal streaming output costs the host's coordinator nothing.
/// Input and resizes come the same way, from the connection's reader.
final class HostTerminals: @unchecked Sendable {
    static let batchDelay = 0.004

    final class Attachment: @unchecked Sendable {
        let id: String, sessionID: String
        let process: PTYProcess
        let outbox: HostOutbox
        let queue: DispatchQueue
        var viewer: UUID?
        // On `queue`:
        private var buffer = Data(), seq = 0, scheduled = false
        /// Output waits until the attach response has been queued, so it comes after it.
        private var held = true, open = true

        init(id: String, sessionID: String, process: PTYProcess, outbox: HostOutbox) {
            self.id = id; self.sessionID = sessionID; self.process = process; self.outbox = outbox
            queue = DispatchQueue(label: "ymux.host-terminal.\(id)", qos: .userInitiated)
        }
        func receive(_ data: Data) {
            queue.async { [self] in
                guard open else { return }
                buffer.append(data)
                if held { if buffer.count > 4 * 1024 * 1024 { buffer.removeFirst(buffer.count - 4 * 1024 * 1024) }; return }
                if buffer.count >= HostAPI.TerminalOutput.maximumLength { flush() }
                else if !scheduled {
                    scheduled = true
                    queue.asyncAfter(deadline: .now() + HostTerminals.batchDelay) { [self] in scheduled = false; flush() }
                }
            }
        }
        func release() { queue.async { [self] in held = false; flush() } }
        private func flush() {
            guard open, !held, !buffer.isEmpty else { return }
            var offset = 0
            while offset < buffer.count {
                let end = min(buffer.count, offset + HostAPI.TerminalOutput.maximumLength)
                seq += 1
                outbox.enqueue(HostEventMessage(event: HostAPI.Event.terminalOutput.rawValue,
                                                params: HostAPI.TerminalOutput(terminalID: id, seq: seq, data: buffer.subdata(in: offset..<end))))
                offset = end
            }
            buffer.removeAll(keepingCapacity: true)
        }
        /// Sends what's buffered, then `terminal.ended`; nothing after that.
        func end(status: Int?, reason: String) {
            queue.async { [self] in
                guard open else { return }
                held = false; flush(); open = false
                outbox.enqueue(HostEventMessage(event: HostAPI.Event.terminalEnded.rawValue, params: HostAPI.TerminalEnded(terminalID: id, status: status, reason: reason)))
            }
        }
        func close() { queue.async { [self] in open = false; buffer = Data() } }
    }

    private let lock = NSLock()
    private var attachments: [String: Attachment] = [:]
    /// Called with the session whenever the person types into its terminal. Set before any attach.
    var onInput: (@Sendable (String, TerminalInputKind) -> Void)?

    /// Starts viewing `process` for this connection. Its output is held until `start`.
    func attach(_ process: PTYProcess, sessionID: String, outbox: HostOutbox) -> HostAPI.TerminalAttached {
        let attachment = Attachment(id: UUID().uuidString, sessionID: sessionID, process: process, outbox: outbox)
        attachment.viewer = process.attach { [weak attachment] data in attachment?.receive(data) }
        process.onExit { [weak self, weak attachment] status in
            guard let self, let attachment, self.remove(attachment.id) != nil else { return }
            attachment.end(status: status.map(Int.init), reason: "exited")
        }
        lock.withLock { attachments[attachment.id] = attachment }
        return HostAPI.TerminalAttached(terminalID: attachment.id, sessionID: sessionID, prelude: process.modePrelude, recentText: process.text(characters: 2000))
    }

    /// After the attach response is queued: sends held output and asks the program to
    /// redraw at the client's size. A program redraws only when its size changes, so a
    /// terminal already that size is first made one row shorter.
    func start(_ id: String, columns: Int, rows: Int) {
        guard let attachment = lock.withLock({ attachments[id] }) else { return }
        attachment.release()
        let process = attachment.process, size = process.terminalSize
        if size.columns == columns && size.rows == rows {
            process.resize(columns: columns, rows: max(1, rows - 1))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) { process.resize(columns: columns, rows: rows) }
        } else {
            process.resize(columns: columns, rows: rows)
        }
    }

    /// Types into the terminal; false if this connection has no such attachment.
    @discardableResult func input(_ input: HostAPI.TerminalInput, outbox: HostOutbox) -> Bool {
        guard let attachment = owned(input.terminalID, by: outbox) else { return false }
        if let onInput {
            let kind = TerminalInputKind.of(input.data)
            if kind != .report { onInput(attachment.sessionID, kind) }
        }
        attachment.process.write(input.data)
        return true
    }
    @discardableResult func resize(_ resize: HostAPI.TerminalResize, outbox: HostOutbox) -> Bool {
        guard let attachment = owned(resize.terminalID, by: outbox) else { return false }
        attachment.process.resize(columns: min(1000, max(2, resize.columns)), rows: min(1000, max(2, resize.rows)))
        return true
    }
    /// Stops viewing; the program keeps running. Returns the session it showed.
    @discardableResult func detach(_ id: String, outbox: HostOutbox) -> String? {
        guard owned(id, by: outbox) != nil, let attachment = remove(id) else { return nil }
        if let viewer = attachment.viewer { attachment.process.detach(viewer) }
        attachment.close()
        return attachment.sessionID
    }
    /// The connection closed: every attachment it had ends. Returns their sessions.
    func detachAll(_ outbox: HostOutbox) -> [String] {
        let mine = lock.withLock { attachments.values.filter { $0.outbox === outbox } }
        return mine.compactMap { detach($0.id, outbox: outbox) }
    }
    /// Sessions some connection is viewing.
    func viewedSessions() -> Set<String> { lock.withLock { Set(attachments.values.map(\.sessionID)) } }
    var count: Int { lock.withLock { attachments.count } }

    private func owned(_ id: String, by outbox: HostOutbox) -> Attachment? {
        lock.withLock { attachments[id].flatMap { $0.outbox === outbox ? $0 : nil } }
    }
    private func remove(_ id: String) -> Attachment? { lock.withLock { attachments.removeValue(forKey: id) } }
}
