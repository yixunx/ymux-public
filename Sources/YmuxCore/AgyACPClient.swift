import Foundation
#if os(macOS)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Portable (macOS + Linux) JSON-RPC 2.0 client over stdio for `agy acp`.
/// All pipe I/O and JSON line framing run off the main actor; protocol callbacks arrive on `@MainActor`.
final class AgyACPClient: @unchecked Sendable {
    struct PermissionRequest: Sendable {
        let wireID: AnySendable
        let params: UncheckedObject
    }

    struct AnySendable: @unchecked Sendable {
        let value: Any
        init(_ value: Any) { self.value = value }
    }

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let ioQueue = DispatchQueue(label: "ymux.agy.acp.io", qos: .userInitiated)

    private var nextID = 1
    private var pending: [Int: @Sendable (Result<UncheckedObject, Error>) -> Void] = [:]
    private var readBuffer = Data()
    private var stderrTail = Data()
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var closed = false

    var onUpdate: (@MainActor (Object) -> Void)?
    var onPermissionRequest: (@MainActor (Any, Object) -> Void)?
    var onExit: (@MainActor (Int32, String) -> Void)?

    var processIdentifier: pid_t { process.processIdentifier }
    var isRunning: Bool { ioQueue.sync { !closed && process.isRunning } }

    init(executable: String, cwd: String, addDirs: [String], environment: [String: String]) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        var args = ["acp"]
        for dir in addDirs { args += ["--add-dir", dir] }
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var cleanEnv = environment
        for key in Coordinator.inheritedSessionVariables { cleanEnv.removeValue(forKey: key) }
        for key in cleanEnv.keys where key.hasPrefix("YMUX_AGY_") { cleanEnv.removeValue(forKey: key) }
        process.environment = cleanEnv
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdinPipe.throwsWithoutReader()
    }

    func start() throws {
        try process.run()
        let outFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let errFD = stderrPipe.fileHandleForReading.fileDescriptor
        _ = fcntl(outFD, F_SETFL, fcntl(outFD, F_GETFL) | O_NONBLOCK)
        _ = fcntl(errFD, F_SETFL, fcntl(errFD, F_GETFL) | O_NONBLOCK)

        let outSrc = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: ioQueue)
        outSrc.setEventHandler { [weak self] in self?.drainStdout() }
        outSrc.setCancelHandler { [stdoutPipe] in try? stdoutPipe.fileHandleForReading.close() }
        stdoutSource = outSrc

        let errSrc = DispatchSource.makeReadSource(fileDescriptor: errFD, queue: ioQueue)
        errSrc.setEventHandler { [weak self] in self?.drainStderr() }
        errSrc.setCancelHandler { [stderrPipe] in try? stderrPipe.fileHandleForReading.close() }
        stderrSource = errSrc

        process.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            guard let client = self else { return }
            client.ioQueue.async {
                client.handleExit(status: status)
            }
        }
        outSrc.resume()
        errSrc.resume()
    }

    /// Enqueues a JSON-RPC request synchronously onto the serial I/O queue (preserving exact
    /// caller FIFO order for concurrent `session/prompt` and steers) and delivers the reply
    /// on the main queue in wire order.
    func startCall(
        _ method: String,
        params: Object,
        timeout: TimeInterval? = 60,
        completion: @escaping @Sendable (Result<UncheckedObject, Error>) -> Void
    ) {
        let box = UncheckedObject(params)
        ioQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.failure(YmuxError.message("Antigravity ACP client closed"))) }
                return
            }
            guard !self.closed else {
                let message = self.exitFailureMessage()
                DispatchQueue.main.async { completion(.failure(YmuxError.message(message))) }
                return
            }
            let reqID = self.nextID
            self.nextID += 1
            let payload: Object = ["jsonrpc": "2.0", "id": reqID, "method": method, "params": box.value]
            let line: Data
            do {
                line = try Self.encodeLine(payload)
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            self.pending[reqID] = completion
            if let timeout {
                self.ioQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, let waiting = self.pending.removeValue(forKey: reqID) else { return }
                    DispatchQueue.main.async {
                        waiting(.failure(YmuxError.message("Antigravity ACP request '\(method)' timed out after \(Int(timeout))s.")))
                    }
                }
            }
            do {
                try self.stdinPipe.fileHandleForWriting.write(contentsOf: line)
            } catch {
                if let waiting = self.pending.removeValue(forKey: reqID) {
                    DispatchQueue.main.async {
                        waiting(.failure(YmuxError.message("Failed to write to Antigravity ACP: \(error.localizedDescription)")))
                    }
                }
            }
        }
    }

    /// Sends a JSON-RPC request and awaits its result object.
    /// Pass `timeout: nil` for long-running calls such as `session/prompt`.
    func call(_ method: String, params: Object, timeout: TimeInterval? = 60) async throws -> Object {
        let boxed: UncheckedObject = try await withCheckedThrowingContinuation { cont in
            startCall(method, params: params, timeout: timeout) { result in
                cont.resume(with: result)
            }
        }
        return boxed.value
    }

    /// Sends a JSON-RPC notification (no response expected).
    func notify(_ method: String, params: Object) throws {
        let payload: Object = ["jsonrpc": "2.0", "method": method, "params": params]
        let line = try Self.encodeLine(payload)
        try ioQueue.sync {
            guard !closed else { throw YmuxError.message("Antigravity ACP client closed") }
            try stdinPipe.fileHandleForWriting.write(contentsOf: line)
        }
    }

    /// Sends a JSON-RPC response to an incoming server request (such as `session/request_permission`).
    func respond(id: Any, result: Object) throws {
        let payload: Object = ["jsonrpc": "2.0", "id": id, "result": result]
        let line = try Self.encodeLine(payload)
        try ioQueue.sync {
            guard !closed else { throw YmuxError.message("Antigravity ACP client closed") }
            try stdinPipe.fileHandleForWriting.write(contentsOf: line)
        }
    }

    func respondError(id: Any, code: Int, message: String) {
        let payload: Object = ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        guard let line = try? Self.encodeLine(payload) else { return }
        ioQueue.async { [weak self] in
            guard let self, !self.closed else { return }
            try? self.stdinPipe.fileHandleForWriting.write(contentsOf: line)
        }
    }

    /// Gracefully closes stdin and terminates the `agy acp` process if it lingers.
    func stop() {
        ioQueue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.closed = true
            try? self.stdinPipe.fileHandleForWriting.close()
            self.stdoutSource?.cancel(); self.stdoutSource = nil
            self.stderrSource?.cancel(); self.stderrSource = nil
            let waiting = self.pending
            self.pending.removeAll()
            for cont in waiting.values {
                DispatchQueue.main.async { cont(.failure(YmuxError.message("Antigravity session stopped."))) }
            }
            if self.process.isRunning {
                self.process.terminate()
            }
        }
    }

    private func drainStdout() {
        let fd = stdoutPipe.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                readBuffer.append(contentsOf: chunk[0..<n])
                processLines()
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n == 0 {
                stdoutSource?.cancel(); stdoutSource = nil
                if !process.isRunning { handleExit(status: process.terminationStatus) }
            }
            break
        }
    }

    private func drainStderr() {
        let fd = stderrPipe.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                stderrTail.append(contentsOf: chunk[0..<n])
                if stderrTail.count > 8192 { stderrTail = Data(stderrTail.suffix(8192)) }
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n == 0 { stderrSource?.cancel(); stderrSource = nil }
            break
        }
    }

    private func processLines() {
        while let nl = readBuffer.firstIndex(of: 10) {
            let line = Data(readBuffer[..<nl])
            readBuffer.removeSubrange(...nl)
            guard !line.isEmpty, let packet = (try? JSONSerialization.jsonObject(with: line)) as? Object else { continue }
            dispatch(packet)
        }
    }

    private func dispatch(_ packet: Object) {
        if let method = packet["method"] as? String {
            if let reqID = packet["id"] {
                let params = object(packet["params"])
                if method == "session/request_permission" {
                    let wire = AnySendable(reqID)
                    let box = UncheckedObject(params)
                    let handler = onPermissionRequest
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            if let handler {
                                handler(wire.value, box.value)
                            } else {
                                self.respondError(id: wire.value, code: -32601, message: "No permission handler registered")
                            }
                        }
                    }
                } else {
                    respondError(id: reqID, code: -32601, message: "Unsupported ACP client method: \(method)")
                }
            } else if method == "session/update" {
                let box = UncheckedObject(object(packet["params"]))
                let handler = onUpdate
                DispatchQueue.main.async { MainActor.assumeIsolated { handler?(box.value) } }
            }
            return
        }

        guard let id = packet["id"] as? Int, let cont = pending.removeValue(forKey: id) else { return }
        if let err = packet["error"] as? Object {
            let code = err["code"] as? Int ?? -1
            let msg = string(err["message"])
            let detail = msg.isEmpty ? "Antigravity ACP error (\(code))" : msg
            DispatchQueue.main.async { cont(.failure(YmuxError.message(detail))) }
        } else {
            let result = UncheckedObject(object(packet["result"]))
            DispatchQueue.main.async { cont(.success(result)) }
        }
    }

    private func handleExit(status: Int32) {
        guard !closed else { return }
        closed = true
        stdoutSource?.cancel(); stdoutSource = nil
        stderrSource?.cancel(); stderrSource = nil
        let stderrText = String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let message = exitFailureMessage(status: status, stderrText: stderrText)
        let waiting = pending
        pending.removeAll()
        for cont in waiting.values {
            DispatchQueue.main.async { cont(.failure(YmuxError.message(message))) }
        }
        let handler = onExit
        DispatchQueue.main.async { MainActor.assumeIsolated { handler?(status, stderrText) } }
    }

    private func exitFailureMessage(status: Int32? = nil, stderrText: String? = nil) -> String {
        let tail = (stderrText ?? String(decoding: stderrTail, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines)
        var msg = "Antigravity ACP process exited"
        if let status, status != 0 { msg += " (status \(status))" }
        if !tail.isEmpty { msg += ": " + String(tail.suffix(400)) }
        return msg
    }

    private static func encodeLine(_ obj: Object) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: obj)
        data.append(10)
        return data
    }
}
