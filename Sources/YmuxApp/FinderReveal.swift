import SwiftUI
import WebKit
import YmuxCore

/// Only existing items on this Mac. Never interpret a host's absolute path in the
/// Mac's filesystem, even when there happens to be an item with the same name.
enum FinderReveal {
    static let title = "Reveal in Finder"

    static func path(_ path: String?, remote: Bool) -> URL? {
        guard !remote, let path, path.hasPrefix("/"), !path.hasPrefix("//"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !path.split(separator: "/").contains(".."),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func artifact(_ artifact: GoalArtifact, remote: Bool, notePath: String?) -> URL? {
        if let worktree = artifact.worktree { return path(worktree, remote: remote) }
        guard let link = artifact.destination else { return nil }
        if link.scheme?.lowercased() == "obsidian" { return path(notePath, remote: false) }
        return path(LedgerMarkdown.fileLinkPath(link), remote: remote)
    }

    static func reviewFile(_ relative: String, in worktree: String?) -> URL? {
        guard let worktree, !relative.isEmpty, !relative.hasPrefix("/"),
              !relative.split(separator: "/").contains(".."),
              let file = path((worktree as NSString).appendingPathComponent(relative), remote: false),
              file.resolvingSymlinksInPath().path.hasPrefix(URL(fileURLWithPath: worktree).resolvingSymlinksInPath().path + "/")
        else { return nil }
        return file
    }

    static func link(_ url: URL, remote: Bool, assets: URL? = nil, vaults: @autoclosure () -> LocalObsidianVaults) -> URL? {
        // The attachment directory is local even for a remote discussion. Never
        // fetch a file just to display a menu.
        if let assets, url.scheme == "ymux-asset" {
            return LedgerMarkdown.attachmentFile(url, directory: assets) ?? LedgerMarkdown.assetImageFile(url, directory: assets)
        }
        guard let safe = LedgerMarkdown.clickedLink(url) else { return nil }
        if safe.isFileURL { return path(LedgerMarkdown.fileLinkPath(safe), remote: remote) }
        guard safe.scheme?.lowercased() == "obsidian" else { return nil }
        if (safe.host ?? "").isEmpty { return path(safe.path, remote: remote) }
        if let absolute = URLComponents(url: safe, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value {
            return path(absolute, remote: remote)
        }
        return note(safe, vaults: vaults())
    }

    /// Resolve the same synced vault as Open, then find the file (including
    /// Obsidian's implicit .md) using the Artifacts tab's Copy Path rules.
    static func note(_ url: URL, vaults: LocalObsidianVaults) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if parts.host == "vault" {
            let names = parts.path.split(separator: "/")
            guard names.count >= 2 else { return nil }
            parts.host = "open"; parts.path = ""
            parts.queryItems = [.init(name: "vault", value: String(names[0])), .init(name: "file", value: names.dropFirst().joined(separator: "/"))]
        }
        var items = (parts.queryItems ?? []).filter { $0.name != "paneType" }
        guard let index = items.firstIndex(where: { $0.name == "file" }), let name = items[index].value,
              !name.hasPrefix("/"), !name.split(separator: "/").contains(".."),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        func resolve() -> URL? {
            parts.queryItems = items
            guard let link = parts.url, GoalArtifact.validatedURL(link.absoluteString) != nil else { return nil }
            let local: URL
            switch vaults.note(link) {
            case .unchanged: local = link
            case .found(let other): local = other
            case .missing: return nil
            }
            return GoalArtifact(title: "", url: local.absoluteString).filePath(vaults: vaults.all.map(\.path)).map { URL(fileURLWithPath: $0) }
        }
        // Prefer an exact filename before treating a # as a heading.
        if let file = resolve() { return file }
        guard let heading = name.firstIndex(of: "#") else { return nil }
        items[index].value = String(name[..<heading])
        return resolve()
    }

    @MainActor static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @MainActor @ViewBuilder static func button(_ url: URL?) -> some View {
        if let url { Button(title) { reveal(url) } }
    }

    @MainActor static func add(to menu: NSMenu, url: URL?, select: @escaping @MainActor (URL) -> Void = reveal) {
        guard let url else { return }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        menu.addItem(Item(url, select: select))
    }

    @MainActor private final class Item: NSMenuItem {
        let run: () -> Void
        init(_ url: URL, select: @escaping @MainActor (URL) -> Void) {
            run = { select(url) }
            super.init(title: FinderReveal.title, action: #selector(showFile), keyEquivalent: "")
            target = self
        }
        required init(coder: NSCoder) { fatalError() }
        @objc private func showFile() { run() }
    }
}

/// WebKit builds its native menu after dispatching contextmenu. Capture the
/// exact DOM target then, without blocking the main thread or replacing Copy,
/// Paste, selection, etc. Each web view (including the spare) has its own hit.
@MainActor final class WebFileMenu: NSObject, WKScriptMessageHandler {
    private var hit: [String: String]?
    func install(in controller: WKUserContentController) {
        controller.add(self, contentWorld: .defaultClient, name: "ymuxFileMenu")
        controller.addUserScript(WKUserScript(source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
    }
    static let script = """
    document.addEventListener('contextmenu', event => {
        const el = event.target, link = el.closest('a[href]');
        let hit = {};
        if (el.closest('.fh .path, .filelist a')) {
            const section = link ? document.getElementById(link.hash.slice(1)) : el.closest('section.file');
            const open = section?.querySelector('.fh a[href^="ymux-review://open"]');
            const path = open ? new URL(open.href.replaceAll('+', '%2B')).searchParams.get('path') : section?.querySelector('.foldnote[data-p]')?.dataset.p;
            if (path) hit = {path};
        } else if (link) hit = {href: link.getAttribute('href')};
        else if (el.matches('img, video')) hit = {href: el.currentSrc || el.src};
        window.webkit.messageHandlers.ymuxFileMenu.postMessage(hit);
    }, true);
    """
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        hit = message.body as? [String: String]
    }
    func update(_ menu: NSMenu, remote: Bool, assets: URL?, worktree: String? = nil, media: URL? = nil) {
        defer { hit = nil }
        if let path = hit?["path"], !remote {
            FinderReveal.add(to: menu, url: FinderReveal.reviewFile(path, in: worktree))
        } else if let href = hit?["href"], let url = URL(string: href) {
            if url.scheme == ReviewMedia.scheme, url.host == "media", url.pathComponents.count == 2,
               ReviewMedia.isName(url.lastPathComponent), let media {
                FinderReveal.add(to: menu, url: FinderReveal.reviewFile(url.lastPathComponent, in: media.path))
            } else {
                FinderReveal.add(to: menu, url: FinderReveal.link(url, remote: remote, assets: assets, vaults: RemoteHosts.shared.obsidianVaults))
            }
        }
    }
}
