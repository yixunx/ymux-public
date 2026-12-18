import AppKit
import YmuxCore
import YmuxMac

/// Opens a validated link; every link that came from goal data goes through here,
/// so a local file link can't run what it points at. False when its file is gone.
@MainActor enum LocalLinks {
    @discardableResult static func open(_ url: URL) -> Bool {
        if url.scheme?.lowercased() == "obsidian" { return openNote(url) }
        guard url.isFileURL else { return NSWorkspace.shared.open(url) }
        let action = LocalFileLink.action(for: url)
        if case .missing = action { NSSound.beep(); return false }
        return openFile(action)
    }

    static func openGoalLink(_ url: URL, model: any WorkspaceHost, goalID: String) {
        guard let path = LedgerMarkdown.fileLinkPath(url) else { open(url); return }
        let window = NSApp.keyWindow
        if let host = model as? RemoteHost {
            Task { @MainActor in
                do {
                    let copy = try await host.fetchLinkedFile(goalID: goalID, path: path)
                    if !openFile(LocalFileLink.action(for: copy)) {
                        remoteFileAlert(host, path: path, directory: false, reason: "The downloaded copy couldn’t be opened.", window: window)
                    }
                } catch {
                    remoteFileAlert(host, path: path, directory: url.hasDirectoryPath, reason: error.localizedDescription, window: window)
                }
            }
        } else if !openFile(LocalFileLink.action(for: url)) {
            fileAlert(host: "This Mac", path: path, reason: "The file is missing or couldn’t be opened.", window: window)
        }
    }

    private static func openFile(_ action: LocalFileLink.Action) -> Bool {
        switch action {
        case .open(let file): return NSWorkspace.shared.open(file)
        case .openFolder(let folder): return NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
        case .reveal(let file): NSWorkspace.shared.activateFileViewerSelecting([file]); return true
        case .missing: return false
        }
    }

    private static func remoteFileAlert(_ host: RemoteHost, path: String, directory: Bool, reason: String, window: NSWindow?) {
        fileAlert(host: host.config.name, path: path, reason: reason, window: window) {
            guard let error = RemoteVSCode.open(host, path: path, directory: directory) else { return }
            let alert = NSAlert()
            alert.messageText = "Can’t open in VS Code"
            alert.informativeText = error
            if let window, window.isVisible { alert.beginSheetModal(for: window) }
            else { alert.runModal() }
        }
    }

    private static func fileAlert(host: String, path: String, reason: String, window: NSWindow?, openInVSCode: (() -> Void)? = nil) {
        guard !WindowPresentation.staysBehind else { NSLog("ymux: can't open linked file"); return }
        let alert = NSAlert()
        alert.messageText = "Can’t open file from \(host)"
        alert.informativeText = reason + "\n\n" + path
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Copy path")
        if openInVSCode != nil { alert.addButton(withTitle: "Open in VS Code") }
        func handle(_ response: NSApplication.ModalResponse) {
            if response == .alertThirdButtonReturn { openInVSCode?(); return }
            guard response == .alertSecondButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
        if let window, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }
    /// A note in a vault this Mac doesn't have, such as a remote host's copy of the
    /// vault, opens in this Mac's synced vault (#276).
    private static func openNote(_ url: URL) -> Bool {
        switch RemoteHosts.shared.obsidianVaults.note(url) {
        case .unchanged: return NSWorkspace.shared.open(url)
        case .found(let local): return NSWorkspace.shared.open(local)
        case .missing(let vault, let expected):
            guard !WindowPresentation.staysBehind else { NSLog("ymux: linked note unavailable"); return true }
            let alert = NSAlert()
            alert.messageText = "This note isn't in your Obsidian vault yet"
            alert.informativeText = "The link is to the vault “\(vault)”, which this Mac doesn't have, so ymux looked for the same note in your vault and expected \(expected). If it comes from a remote host, try again once your vault sync brings it over."
            alert.runModal()
            return true
        }
    }
}
