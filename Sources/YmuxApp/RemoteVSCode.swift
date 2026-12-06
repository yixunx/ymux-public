import AppKit
import YmuxCore

@MainActor enum RemoteVSCode {
    static var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    /// Returns a message for the surface invoking the button if the link couldn't open.
    static func open(_ host: RemoteHost, path: String, directory: Bool = false, line: Int? = nil) -> String? {
        guard let location = VSCodeRemoteLocation(host: host.config) else {
            return "Set VS Code remote for \(host.config.name) in Settings → Remote hosts. Enter an SSH host or a vscode:// URL template with {path}."
        }
        guard let url = location.url(for: path, directory: directory, line: line) else {
            return "VS Code couldn’t open this remote path: \(path)"
        }
        guard openURL(url) else {
            return "No app could open the VS Code link. Install Visual Studio Code on this Mac and its Remote - SSH extension."
        }
        return nil
    }
}
