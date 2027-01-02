import AppKit
import ImageIO
import SwiftUI
import YmuxCore
import YmuxProtocol

// MARK: - Per-Session UI State Store (survives switching without .id(s.id))

/// Stores per-session panel UI state (drafts, errors, expansion sets, filter, windowing,
/// scroll anchor, unread reply indicator) keyed by `(hostID, sessionID)` so switching
/// sessions reuses the view hierarchy without ever leaking state across sessions.
@MainActor final class AgentFeedSessionStore: ObservableObject {
    struct SessionUIState: Equatable {
        var draft: String = ""
        var sending: Bool = false
        var composerError: String? = nil
        var expandedIDs: Set<String> = []
        var collapsedInTurn: Set<String> = []
        var stepsExpanded: Bool = false
        var showFind: Bool = false
        var findQuery: String = ""
        var windowState: FeedWindowState = FeedWindowState()
        var hasUnseenReply: Bool = false
        var inspection = InspectionDrawerState()

        func automaticRows(in result: FeedBuildResult) -> Set<String> {
            // Only search hits reveal arguments or output. Active tools are
            // tracked separately so a manually opened tool survives group folding.
            result.autoExpandedRowIDs
        }

        func automaticGroups(in result: FeedBuildResult) -> Set<String> {
            result.autoExpandedGroupIDs.union(result.activeTurnGroupIDs.subtracting(collapsedInTurn))
        }
    }

    struct BuildCacheKey: Equatable, Sendable {
        let revision: Int
        let itemCount: Int
        let isActiveTurn: Bool
        let isRemote: Bool
        let canOpenRemoteInVSCode: Bool
        let filterQuery: String
        let visibleTurns: Int
        let maxBlocks: Int
        var locale = Locale.current
        var timeZone = TimeZone.current
        var today = Calendar.current.startOfDay(for: Date())
    }

    @Published private(set) var states: [String: SessionUIState] = [:]

    /// Non-published per-session caches and tracking state so saving scroll anchors,
    /// assistant reply signatures, or presentation snapshots never triggers redundant SwiftUI body passes.
    private var scrollAnchors: [String: FeedScrollAnchor] = [:]
    private var lastAssistantSignatures: [String: String] = [:]
    private var builders: [String: AgentFeedBuilder] = [:]
    private var cacheOrder: [String] = []
    private static let maxCachedSessions = 32

    func state(for key: String) -> SessionUIState {
        states[key] ?? SessionUIState()
    }

    func selectThread(_ threadID: String, for key: String) {
        guard state(for: key).inspection.threadID != threadID else { return }
        update(key) { $0.inspection = InspectionDrawerState(threadID: threadID) }
    }

    func inspection(for key: String, threadID: String) -> Binding<InspectionDrawerState> {
        Binding(get: {
            let saved = self.state(for: key).inspection
            return saved.threadID == threadID ? saved : InspectionDrawerState(threadID: threadID)
        }, set: { value in
            guard self.state(for: key).inspection.threadID == threadID else { return }
            self.update(key) { $0.inspection = value }
        })
    }

    func scrollAnchor(for key: String) -> FeedScrollAnchor? {
        scrollAnchors[key]
    }

    func builder(for key: String) -> AgentFeedBuilder {
        if let idx = cacheOrder.firstIndex(of: key) { cacheOrder.remove(at: idx) }
        cacheOrder.append(key)
        if let existing = builders[key] { return existing }
        if cacheOrder.count > Self.maxCachedSessions {
            builders.removeValue(forKey: cacheOrder.removeFirst())
        }
        let builder = AgentFeedBuilder()
        builders[key] = builder
        return builder
    }

    func update(_ key: String, _ mutate: (inout SessionUIState) -> Void) {
        var copy = states[key] ?? SessionUIState()
        mutate(&copy)
        if states[key] != copy {
            states[key] = copy
        }
    }

    func isExpanded(_ id: String, for key: String) -> Bool {
        states[key]?.expandedIDs.contains(id) ?? false
    }

    func toggleExpanded(_ id: String, for key: String, in result: FeedBuildResult? = nil) {
        // A search hit must stay visible without changing the user's unfiltered choice.
        guard result?.autoExpandedGroupIDs.contains(id) != true,
              result?.autoExpandedRowIDs.contains(id) != true else { return }
        let tool = result?.activeTurnRowIDs.contains(id) == true
        let automatic = result?.activeTurnGroupIDs.contains(id) == true
        update(key) { s in
            if s.expandedIDs.contains(id) || (automatic && !s.collapsedInTurn.contains(id)) {
                s.expandedIDs.remove(id)
                s.expandedIDs.remove("keep:" + id)
                if automatic { s.collapsedInTurn.insert(id) }
            } else {
                s.collapsedInTurn.remove(id)
                s.expandedIDs.insert(id)
                // A reopened tool remains visible even when its group folds at turn end.
                if tool { s.expandedIDs.insert("keep:" + id) }
            }
        }
    }

    func clearTurnOverrides(for key: String) {
        guard states[key]?.collapsedInTurn.isEmpty == false else { return }
        update(key) { $0.collapsedInTurn.removeAll() }
    }

    /// Atomically saves the outgoing session's scroll anchor and restores the incoming session's
    /// scroll anchor when switching sessions in a reused panel shell. When returning to a session
    /// pinned to the bottom (the common case), resets its tail window back to the compact default
    /// so previously scrolled-up sessions don't stay heavy to switch back into.
    func switchActiveSession(
        from activeKey: inout String?,
        to newKey: String,
        scrollController: AgentFeedScrollController
    ) {
        guard activeKey != newKey else { return }
        if let oldKey = activeKey {
            scrollAnchors[oldKey] = scrollController.captureAnchor()
            clearTurnOverrides(for: oldKey)
        }
        activeKey = newKey
        let restored = scrollAnchors[newKey]
        if restored == nil || restored?.isPinnedToBottom == true {
            if let existing = states[newKey], existing.windowState != FeedWindowState() {
                update(newKey) { $0.windowState = FeedWindowState() }
            }
        }
        scrollController.restoreAnchor(restored)
    }

    func saveAnchorIfActive(
        _ key: String,
        activeKey: String?,
        scrollController: AgentFeedScrollController
    ) {
        guard activeKey == key else { return }
        scrollAnchors[key] = scrollController.captureAnchor()
    }

    /// Records the latest assistant reply signature and sets `hasUnseenReply` if a new or
    /// growing assistant reply arrived while the user is scrolled away from the bottom.
    func observeAssistantReply(items: [AgentFeedItem], isPinnedToBottom: Bool, for key: String) {
        let signature: String? = items.last(where: { $0.kind == .assistant }).map { item in
            "\(item.id):\(item.text.count)"
        }
        if isPinnedToBottom {
            lastAssistantSignatures[key] = signature
            if states[key]?.hasUnseenReply == true {
                update(key) { $0.hasUnseenReply = false }
            }
            return
        }
        // Unpinned: if we already had a baseline signature and it changed to a non-nil reply, flag unseen reply.
        if let signature, let previous = lastAssistantSignatures[key], signature != previous {
            lastAssistantSignatures[key] = signature
            if states[key]?.hasUnseenReply != true {
                update(key) { $0.hasUnseenReply = true }
            }
        } else if lastAssistantSignatures[key] == nil, let signature {
            lastAssistantSignatures[key] = signature
        }
    }

    func clearUnseenReply(for key: String) {
        if states[key]?.hasUnseenReply == true {
            update(key) { $0.hasUnseenReply = false }
        }
    }
}

// MARK: - Stable Action Router (avoids per-render closure invalidation)

/// Reference-stable action router passed to feed rows so `AgentSessionFeedView.body` never
/// allocates new closure structs that invalidate unchanged rows.
@MainActor final class AgentFeedActionRouter: ObservableObject {
    private weak var host: (any WorkspaceHost)?
    private var sessionID: String = ""
    private var goalID: String? = nil

    var isRemote: Bool { host?.view.isRemote ?? false }
    static func canOpenRemoteInVSCode(_ host: any WorkspaceHost) -> Bool {
        (host as? RemoteHost).map { VSCodeRemoteLocation(host: $0.config) != nil } ?? false
    }

    func configure(model: any WorkspaceHost, session: Session) {
        self.host = model
        self.sessionID = session.id
        self.goalID = model.view.goalID(of: session)
    }

    func attachmentDirectories(for session: Session) -> [URL] {
        guard let host, !host.view.isRemote else { return [] }
        var dirs: [URL] = []
        if session.isGoalManager, let d = host.discussionAttachmentDirectory(.goalManager) {
            dirs.append(d)
        }
        if session.isQuickChat, let d = host.discussionAttachmentDirectory(.quickChat) {
            dirs.append(d)
        }
        if let gid = host.view.goalID(of: session),
           let ledgerDir = host.goalLedgerURL(gid)?.deletingLastPathComponent() {
            dirs.append(ledgerDir)
        }
        return dirs
    }

    func fullOutputCandidates(for items: [AgentFeedItem], tailTurns: Int? = nil) -> [String: String] {
        guard let host, !host.view.isRemote else { return [:] }
        var outputs: [String: String] = [:]
        // Match the builder's turn boundary without materializing a slice.
        // Search spans the full history. Swift strings share immutable storage.
        var remaining = tailTurns ?? Int.max
        for item in items.reversed() {
            if item.kind == .user {
                remaining -= 1
                if remaining == 0 { break }
            }
            guard item.outputTruncated == true, (item.outputFile ?? "").isEmpty else { continue }
            if let entry = host.fullToolOutputEntry(sessionID: sessionID, itemID: item.id), entry.isComplete {
                outputs[item.id] = entry.text
            }
        }
        return outputs
    }

    func openLocalFile(_ path: String) -> String? {
        guard !isRemote else { return "Remote files cannot be opened as local paths." }
        guard LocalLinks.open(URL(fileURLWithPath: path)) else {
            return "File no longer exists or could not be opened."
        }
        return nil
    }

    func openControlledAttachment(_ url: URL) -> String? {
        guard !isRemote else { return "Remote attachments cannot be opened locally." }
        guard LocalLinks.open(url) else {
            return "Attachment no longer exists or could not be opened."
        }
        return nil
    }

    func openTextInEditor(_ text: String, title: String?, itemID: String) -> String? {
        do {
            let url = try AgyToolOutputFiles.writeTemporaryOutput(text, title: title, itemID: itemID)
            guard LocalLinks.open(url) else {
                return "No app could open the output file."
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func verifiedCompleteFullOutput(for item: AgentFeedItem) -> String? {
        guard let host, !host.view.isRemote else { return nil }
        guard let entry = host.fullToolOutputEntry(sessionID: sessionID, itemID: item.id),
              entry.isComplete else {
            return nil
        }
        if let expectedTotal = item.outputTotalChars, entry.text.count < expectedTotal {
            return nil
        }
        return entry.text.isEmpty ? nil : entry.text
    }

    func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func openRemoteInVSCode(_ path: String) -> String? {
        guard let remoteHost = host as? RemoteHost else {
            return "Remote host is unavailable."
        }
        return RemoteVSCode.open(remoteHost, path: path, directory: false)
    }

    func openMarkdownLink(_ url: URL) {
        if ReviewLinks.open(url) { return }
        guard let safe = LedgerMarkdown.linkURL(url.absoluteString) ?? LedgerMarkdown.clickedLink(url) else {
            return
        }
        if let host, let goalID {
            LocalLinks.openGoalLink(safe, model: host, goalID: goalID)
        } else {
            if isRemote && safe.isFileURL { return }
            LocalLinks.open(safe)
        }
    }
}

// MARK: - Cached Attachment Thumbnails

@MainActor final class FeedThumbnailCache {
    static let shared = FeedThumbnailCache()
    private var cache: [URL: NSImage] = [:]
    private var order: [URL] = []
    private let maxCount = 64

    func thumbnail(for url: URL, maxPixelSize: Int = 220) -> NSImage? {
        if let hit = cache[url] { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        if cache.count >= maxCount, let evicted = order.first {
            order.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        cache[url] = image
        order.append(url)
        return image
    }
}

// MARK: - Wrapping Flow Layout for Attachments

struct FeedFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            maxUsedWidth = max(maxUsedWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxWidth, maxUsedWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
