import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Runs an approved script trigger version. The script gets its arguments on stdin
/// (and in `YMUX_ARGS`), never on a command line, the approved environment and its own state
/// folder as the working directory. Exit 0 with its lines on stdout is a successful poll;
/// anything else is a failure, shown with the end of its stderr.
enum TriggerScript {
    static let outputLimit = 256 * 1024
    static let lineLimit = 2000
    static let errorTail = 500

    static func folder(_ directory: URL) -> URL { directory.appendingPathComponent("triggers", isDirectory: true) }

    /// The file ymux runs, `<data>/triggers/scripts/<id>-<version>`: written from the saved
    /// version with mode 0500 the first time, and checked against the version's hash before
    /// every run. A file changed on disk isn't run.
    static func scriptFile(_ version: TriggerVersion, directory: URL) throws -> String {
        guard TriggerVersion.hash(version.manifest, script: version.script) == version.version else {
            throw YmuxError.message("The saved script of \(version.triggerID) doesn't match its version \(version.shortVersion); ymux won't run it")
        }
        let scripts = folder(directory).appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = scripts.appendingPathComponent("\(version.triggerID)-\(version.version)")
        if !FileManager.default.fileExists(atPath: file.path) {
            let temporary = scripts.appendingPathComponent(".\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: temporary.path, contents: Data(version.script.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw YmuxError.message("Couldn't write the script of \(version.triggerID) to \(scripts.path)")
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: temporary.path)
            guard rename(temporary.path, file.path) == 0 else {
                try? FileManager.default.removeItem(at: temporary)
                throw YmuxError.message("Couldn't write the script of \(version.triggerID): \(String(cString: strerror(errno)))")
            }
        }
        let data = (try? Data(contentsOf: file)) ?? Data()
        guard data == Data(version.script.utf8) else {
            throw YmuxError.message("The script file \(file.path) changed on disk, so ymux won't run it. Delete the file and ymux writes it again from the approved version.")
        }
        return file.path
    }

    /// The working directory of the runs with one poll key, kept between them; ymux removes
    /// it once no check waits on that key (`Coordinator.removeUnusedTriggerState`).
    static func stateDirectory(key: String, directory: URL) -> URL {
        folder(directory).appendingPathComponent("state", isDirectory: true).appendingPathComponent(stateName(key), isDirectory: true)
    }
    static func stateName(_ key: String) -> String {
        String(key.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-@".contains($0)) ? $0 : "_" })
    }

    static func environment(_ version: TriggerVersion, args: TriggerArgs, state: URL) throws -> [String: String] {
        var environment = GitHubCLI.environment()
        // Resolve only the requested names, on the host that actually spawns the script.
        for name in version.manifest.env ?? [] {
            guard let value = getenv(name) else { throw YmuxError.message("Host environment variable \(name) is not set") }
            guard let text = String(validatingCString: value) else { throw YmuxError.message("Host environment variable \(name) isn't UTF-8") }
            environment[name] = text
        }
        environment["YMUX_TRIGGER"] = version.triggerID
        environment["YMUX_TRIGGER_VERSION"] = version.version
        environment["YMUX_ARGS"] = args.canonicalJSON
        environment["YMUX_STATE_DIR"] = state.path
        return environment
    }

    /// One run. Returns the lines; throws the failure to record.
    static func run(_ version: TriggerVersion, args: TriggerArgs, key: String, directory: URL, cancel: ProcessCancel? = nil) throws -> [String] {
        let path = try scriptFile(version, directory: directory)
        let state = stateDirectory(key: key, directory: directory)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let timeout = TimeInterval(version.manifest.timeoutSeconds)
        let result = try ReviewProcess.run(path, [], environment: environment(version, args: args, state: state), input: Data(args.canonicalJSON.utf8),
                                           directory: state.path, timeout: timeout, outputLimit: outputLimit, errorLimit: 64 * 1024, cancel: cancel)
        if result.cancelled { throw YmuxError.message("Stopped: the trigger version was revoked") }
        if result.timedOut { throw YmuxError.message("Timed out after \(Int(timeout)) s" + tail(result.errors)) }
        if result.tooLarge { throw YmuxError.message("Printed more than \(outputLimit / 1024) KB") }
        guard result.status == 0 else {
            throw YmuxError.message((result.status < 0 ? "Ended by a signal" : "Exited with status \(result.status)") + tail(result.errors))
        }
        return try lines(result.output)
    }

    /// stdout as lines: control characters cleared, each cut to 300 characters; empty lines and
    /// lines starting with # left out; more than 2000 is a failure.
    static func lines(_ output: Data) throws -> [String] {
        var lines: [String] = []
        for raw in String(decoding: output, as: UTF8.self).split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = PullRequestLines.word(String(raw))
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            lines.append(line)
            guard lines.count <= lineLimit else { throw YmuxError.message("Printed more than \(lineLimit) lines") }
        }
        return lines
    }

    /// The end of stderr, for the error the panel and the lead see.
    static func tail(_ errors: Data) -> String {
        let text = String(decoding: errors, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let cleaned = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) && $0 != "\n" ? " " : Character($0) })
        return ": " + String(cleaned.suffix(errorTail))
    }
}
