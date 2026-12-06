import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Opens a folder with an editor's command-line launcher (`idea`, `code`).
public enum ExternalEditor {
    /// Finder-launched apps don't get the shell's PATH, so look where the
    /// launchers are usually installed too.
    static func executable(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/usr/local/bin", "/opt/homebrew/bin", home + "/.local/bin", home + "/bin", home + "/Library/Application Support/JetBrains/Toolbox/scripts"]
        return folders.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs the launcher directly when it's an executable file; otherwise asks
    /// the login shell, so an alias (`alias code=surf`) or a PATH set in the
    /// shell's startup files works the way it does in Terminal. Blocks for up
    /// to `timeout` while the shell starts; call it off the main thread.
    public static func open(_ path: String, with name: String, shell: String? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment, timeout: TimeInterval = 10) throws {
        try open(arguments: [path], with: name, shell: shell, environment: environment, timeout: timeout)
    }

    /// The real path of `path` inside the checkout `folder`, or nil when it
    /// doesn't exist, isn't a regular file, or resolves (through any symlink in
    /// it) outside the checkout's own real path (#188 review R23-5).
    public static func containedFile(_ path: String, in folder: String) -> (file: String, folder: String)? {
        func real(_ path: String) -> String? {
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        guard !path.hasPrefix("/"), let root = real(folder), let file = real(URL(fileURLWithPath: folder).appendingPathComponent(path).path),
              file.hasPrefix(root == "/" ? root : root + "/") else { return nil }
        var info = stat()
        guard stat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (file, root)
    }

    /// Opens `file` at `line` inside the project folder `folder` (#188):
    /// `code folder --goto file:line`, `idea folder --line N file`. IDEA handles
    /// its paths in order: it opens the folder as a project, or brings that
    /// project's window forward when it's already open, then opens the file in
    /// the open project that contains it. Given only the file, it used the window
    /// focused last, often another worktree's (#224).
    public static func open(file: String, line: Int, folder: String, with name: String, shell: String? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment, timeout: TimeInterval = 10) throws {
        try open(arguments: arguments(file: file, line: line, folder: folder, editor: name), with: name, shell: shell, environment: environment, timeout: timeout)
    }
    static func arguments(file: String, line: Int, folder: String, editor: String) -> [String] {
        switch editor {
        case "idea": return [folder, "--line", String(max(1, line)), file]
        default: return [folder, "--goto", file + ":" + String(max(1, line))]
        }
    }

    static func open(arguments: [String], with name: String, shell: String? = nil,
                     environment: [String: String] = ProcessInfo.processInfo.environment, timeout: TimeInterval = 10) throws {
        precondition(name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }, "editor command must be a plain name")
        let shell = shell ?? ShellEnvironment.shell
        let found = executable(name, environment: environment)
        var environment = environment
        environment["PATH"] = ["/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin", environment["PATH"] ?? ""].joined(separator: ":")
        let process = Process()
        if let executable = found {
            process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        } else {
            // The name is written into the script so the shell expands aliases.
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-ilc", "command -v \(name) >/dev/null 2>&1 || exit 127\n\(name) \"$@\"", "ymux"] + arguments
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { throw YmuxError.message("Couldn't start the \(name) command: \(error.localizedDescription)") }
        // A launcher that keeps running (it waits for the editor) has started it.
        guard finished.wait(timeout: .now() + timeout) == .success else { return }
        switch process.terminationStatus {
        case 0: return
        case 127: throw YmuxError.message("Couldn't find the \(name) command in /usr/local/bin, /opt/homebrew/bin or your login shell (\(shell)). Install its command-line launcher or define it in your shell startup files, then try again.")
        case let status: throw YmuxError.message("The \(name) command failed (exit status \(status)).")
        }
    }
}
