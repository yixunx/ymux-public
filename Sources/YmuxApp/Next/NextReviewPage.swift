import SwiftUI
import AppKit
import WebKit
import YmuxCore
import YmuxProtocol
import YmuxMac
import YmuxCanvas

extension Notification.Name {
    /// Opens a review (object: its guide ID) in its own sidebar item (#188, #309).
    static let openReviewGuide = Notification.Name("ymuxOpenReviewGuide")
    static let reviewsDeleted = Notification.Name("ymuxReviewsDeleted")
}

/// Routes `ymux://` links from human actions, the discussion, review pages and terminals: a
/// `ymux://review?guide=…` (#188) to the review's sidebar item (#309) and a `ymux://goal?id=…`
/// (#478) to the goal, which the workspace window opens on whichever host has them.
@MainActor enum ReviewLinks {
    /// Handles a guide, goal or trigger link; false for any other URL.
    static func open(_ url: URL) -> Bool {
        // A proposed trigger's approval card, in the Triggers tab.
        if TriggerLinks.open(url) { return true }
        if let goal = GoalReference.target(url) { GoalMentionHosts.shared.open(goal); return true }
        guard let id = LedgerMarkdown.reviewGuideID(url) else { return false }
        NotificationCenter.default.post(name: .openReviewGuide, object: id)
        return true
    }
    /// In `openReviewGuide`'s user info: opened from the goal's Reviews tab (#323), so a review
    /// marked done isn't brought back by opening it.
    static let keepListing = "keepListing"
}

/// The Review tab's keys (#188 round 2), for the `?` card. Settings → Keyboard Shortcuts changes them (#519).
@MainActor enum ReviewShortcuts {
    static var list: [(keys: String, text: String)] {
        let rows: [(String?, String)] = [
            (Shortcuts.list(.reviewNext, .reviewPrevious), "Next / previous: Summary, each step, Unassigned"),
            (Shortcuts.keys(.reviewViewed), "Mark the step viewed and go to the next"),
            (Shortcuts.list(.reviewNextBlock, .reviewPreviousBlock), "Next / previous block of changes (threads in Comments)"),
            (Shortcuts.keys(.reviewOpen), "Open the highlighted block, or the first, in your editor"),
            (Shortcuts.keys(.reviewExpand), "Show a collapsed change (the highlighted one, else the first in view), or collapse it again"),
            (Shortcuts.keys(.reviewComment), "Comment on the selected lines"),
            (Shortcuts.keys(.reviewSideBySide), "Show diffs side by side, or unified again (all reviews)"),
            ((Shortcuts.keys(.send).map { $0 + " · " } ?? "") + "Esc", Shortcuts.keys(.send) == nil ? "In a comment box: cancel" : "In a comment box: send / cancel"),
            (Shortcuts.keys(.reviewCommentMode), "Switch where a new comment goes"),
            ("⌘F · ⌘G · ⇧⌘G", "Find in the page / next / previous match"),
            (Shortcuts.keys(.reviewKeys), "Show or hide these keys"),
            (Shortcuts.keys(.showReview), "The goal's review, or the page from its row"),
        ]
        return rows.compactMap { keys, text in keys.map { ($0, text) } }
    }
}

/// What a review page remembers per review (guide ID) while ymux runs (#188 round 2; per
/// goal until #309): the version, view, unfolded code and comment drafts, plus each page's
/// scroll position and the drafts' text. Going to another sidebar item recreates the page,
/// which starts from here.
@MainActor final class ReviewMemory: ObservableObject {
    static let shared = ReviewMemory()
    struct Page: Equatable {
        /// The version shown. Nil until the page first shows the guide, which then
        /// keeps that version: a new one doesn't replace the page the reviewer is
        /// reading (#194); the banner offers it.
        var version: Int?
        var view: ReviewView = .summary
        var expansion = ReviewExpansion()
        /// Untracked files the reviewer asked to load in full.
        var loadPaths: Set<String> = []
        var drafts: [ReviewDraft] = []
    }
    @Published var pages: [String: Page] = [:]
    // Not published: these change as the reviewer scrolls and types, without a re-render.
    var scrolls: [String: Double] = [:]
    var texts: [String: String] = [:]
    /// The editor `o` uses: the one last opened from a review.
    var editor = "idea"
    /// The last draft cancelled with text, for Restore.
    var discarded: (guide: String, draft: ReviewDraft, text: String)?
    struct Checkout: Hashable {
        var hostID: String?
        var path: String
    }
    /// Per checkout, the PR its work is in and the most recent lookup (#236, #377).
    @Published var pullRequests: [Checkout: ReviewPullRequest] = [:]
    /// Posting each review's comments (#452): its state, the plan waiting for confirmation, and
    /// reviews whose proofreading request is being sent. Kept here, as a post outlives the page.
    @Published var posts: [String: ReviewPostState] = [:]
    @Published var postPlans: [String: ShownReviewPostPlan] = [:]
    @Published var proofreadsSending: Set<String> = []
    var pullRequestChecks: [Checkout: (head: String, at: Date, ticket: UUID)] = [:]
    /// Where the reviewer was in the guide (#376): what its page opens on the first time.
    var startView: (String) -> ReviewView = { _ in .summary }
    var positions: ReviewPositionStore?
    func remove(_ guideIDs: Set<String>) {
        for id in guideIDs {
            for draft in pages.removeValue(forKey: id)?.drafts ?? [] { texts[draft.id] = nil }
            posts[id] = nil
            postPlans[id] = nil
            proofreadsSending.remove(id)
        }
        scrolls = scrolls.filter { key, _ in !guideIDs.contains(String(key.prefix { $0 != "|" })) }
        if let discarded, guideIDs.contains(discarded.guide) { self.discarded = nil }
        positions?.remove(guideIDs)
    }

    func starting(_ guide: String) -> Page { var page = Page(); page.view = startView(guide); return page }
    func update(_ guide: String, _ change: (inout Page) -> Void) {
        let before = pages[guide]
        var page = before ?? starting(guide)
        let shown = page.view
        change(&page)
        if pages[guide] != page { pages[guide] = page }
        // Moving between steps is kept across restarts; opening where it was isn't a move.
        if page.view != (before?.view ?? shown) { positions?.record(guide, view: page.view) }
    }
}

/// A code step has a circle from the first frame, but no action until the diff
/// establishes its fingerprint. Non-step rows without a viewed state have neither.
struct ReviewViewedControl: View {
    @Environment(\.workspaceTheme) private var theme
    let viewed: Bool?
    let number: Int?
    let toggle: (() -> Void)?

    var body: some View {
        if let viewed {
            let mark = Image(systemName: viewed ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(viewed ? theme.successColor : .secondary)
                .frame(width: 20, height: 20)
            if let toggle {
                Button(action: toggle) { mark.contentShape(Rectangle()) }
                    .buttonStyle(.borderless)
                    .help(viewed ? "Viewed; click to mark not viewed" : "Mark viewed")
                    .accessibilityLabel(viewed ? "Mark \(number.map { "step \($0)" } ?? "summary") not viewed" : "Mark \(number.map { "step \($0)" } ?? "summary") viewed")
            } else {
                mark.accessibilityHidden(true).allowsHitTesting(false)
            }
        }
    }
}

/// A review's page (#188): the lead's guided review of one of the goal's git checkouts,
/// shown by the review's own sidebar item (#309; a tab of the goal's page before).
/// Steps and status are native; the step content is HTML in a web view with page
/// JavaScript off, like the discussion.
struct NextReviewPage: View {
    /// The step list and the page side by side, plus the divider, fit the middle
    /// column at its narrowest (#226).
    static let stepListMinWidth: CGFloat = 140
    static let pageMinWidth = WorkspaceLayout.detailMinWidth - stepListMinWidth - 10
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    @Environment(\.workspaceKeyboard) private var keyboard
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let goal: Goal
    /// The review shown: one of the goal's guides.
    let guideID: String
    @ObservedObject private var memory = ReviewMemory.shared
    @State private var source: ReviewSource?
    @State private var loading = false
    @State private var showReadStatus = false
    @State private var refresh = 0
    @State private var notice: String?
    @State private var restorable = false
    @State private var fetching = false
    @State private var showKeys = false
    /// A comment box to focus after the next render.
    @State private var focusRequest: ReviewFocusRequest?
    /// Lines a link to code asked to show (round 4).
    @State private var revealRequest: ReviewReveal?
    /// Attach files (#256): the comment box choosing them, and their Markdown for it.
    @State private var attaching = false
    @State private var attachDraft: String?
    @State private var insertRequest: ReviewInsertRequest?
    @State private var cache = ReviewRenderCache()
    /// The kept comment the reviewer asked to delete (#286), until they confirm.
    @State private var deletingComment: (guideID: String, comment: ReviewComment)?
    /// ⌘F in the page (round 4): the query and its matches.
    @State private var find: LedgerFind?
    @State private var findResult = (count: 0, index: -1)
    @FocusState private var findFocused: Bool
    /// The page's width, for side-by-side diffs (#308); 0 until measured.
    @State private var pageWidth: CGFloat = 0
    @State private var openingFile = false
    @State private var fileEdit: OpenFileEdit?

    @State private var inlineEdit: OpenInlineEdit?
    @State private var discardInline: InlineDiscard?
    @State private var editedPaths: Set<String> = []

    private struct OpenInlineEdit {
        let edit: ReviewFileEdit
        let owner: Coordinator
        let view: ReviewView
        let version: Int
        var markup: ReviewPage.InlineEdit
    }

    private enum InlineDiscard: String {
        case cancelhunk, reloadhunk, wholehunk
        var button: String {
            switch self {
            case .cancelhunk: "Discard"
            case .reloadhunk: "Reload Diff"
            case .wholehunk: "Open Whole File"
            }
        }
    }

    private struct OpenFileEdit: Identifiable {
        let id = UUID()
        let edit: ReviewFileEdit
        let owner: Coordinator
    }

    private var page: ReviewMemory.Page { memory.pages[guideID] ?? memory.starting(guideID) }
    private func update(_ change: (inout ReviewMemory.Page) -> Void) {
        guard model.view.reviewGuide(guideID) != nil else { return }
        memory.update(guideID, change)
        reportDraft()
    }

    private func reportDraft() {
        let hasText = page.drafts.contains { draft in
            guard let text = memory.texts[draft.id], text.contains(where: { !$0.isWhitespace }) else { return false }
            if case .edit(let comment) = draft.target { return model.view.reviewGuide(guideID)?.comment(comment)?.textToPost != text }
            return true
        }
        model.reportReviewDraft(guideID: guideID, hasText: hasText)
    }
    private var view: ReviewView { page.view }
    private var guide: ReviewGuide? { goal.reviewGuides?.first { $0.id == guideID } }

    var body: some View {
        Group {
            if let guide {
                content(guide)
            } else {
                ContentUnavailableView("Review unavailable", systemImage: "list.bullet.rectangle",
                                       description: Text(model.reviewUnavailableNote ?? "This goal no longer has this review."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(item: $fileEdit) { opened in
            ReviewFileEditor(edit: opened.edit, worktree: opened.owner.view.isRemote ? nil : guide?.worktree, save: { try await opened.owner.saveReviewFile($0, text: $1) },
                             reload: { try await opened.owner.openReviewFile(guideID: guideID, path: $0.path, line: $0.line) },
                             finish: { error in
                                 fileEdit = nil
                                 didSaveFile(opened.edit.path, notificationError: error)
                             }, close: { fileEdit = nil })
        }
        .alert("Discard unsaved edits?", isPresented: Binding(get: { discardInline != nil }, set: { if !$0 { discardInline = nil } }),
               presenting: discardInline) { action in
            Button("Keep Editing", role: .cancel) { }
            Button(action.button, role: .destructive) { finishInline(action) }
        }
        .onAppear { showLatestOnReturn() }
        // Each view shown is a place for back/forward (#190).
        .onChange(of: guide.map { NavigationPlace.Review(guideID: $0.id, view: view) }) { _, review in
            if let review { keyboard?.visited(NavigationPlace(.review(goal: goal.id, guide: review.guideID), review: review)) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh += 1 }
        .fileImporter(isPresented: $attaching, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard let id = attachDraft else { return }
            attachDraft = nil
            do {
                let urls = try result.get()
                guard urls.count <= 20 else { throw YmuxError.message("Attach up to 20 files at a time") }
                let markdown = try urls.map { try model.importGoalLedgerFile(goal.id, url: $0) }.joined(separator: "\n\n")
                setDraftError(id, nil)
                insertRequest = ReviewInsertRequest(draft: id, text: markdown + "\n")
            } catch { setDraftError(id, error.localizedDescription) }
        }
        // What Post will send, confirmed before anything goes to GitHub (#452).
        .sheet(item: Binding(get: { memory.postPlans[guideID] }, set: { if $0 == nil { memory.postPlans[guideID] = nil } })) { shown in
            ReviewPostSheet(plan: shown.plan, post: { confirmPost(shown.plan) }, cancel: { memory.postPlans[guideID] = nil })
        }
        // As the discussion asks before deleting a message.
        .alert("Delete this comment?", isPresented: Binding(get: { deletingComment != nil }, set: { if !$0 { deletingComment = nil } }), presenting: deletingComment) { target in
            Button("Cancel", role: .cancel) { deletingComment = nil }
            Button("Delete", role: .destructive) { deleteComment(target.guideID, target.comment.id) }
        } message: { _ in Text("It won't be posted. It was never sent to the lead.") }
        // Edit › Find (⌘F), Find Next (⌘G) and Find Previous (⇧⌘G) search the page shown.
        .onReceive(NotificationCenter.default.publisher(for: .discussionFind)) { note in
            guard workspace.receivesRequests, guide != nil, let operation = note.object as? DiscussionFindOperation else { return }
            switch operation {
            case .open: if find == nil { find = LedgerFind() }; findFocused = true
            case .next: findStep(1)
            case .previous: findStep(-1)
            }
        }
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in this page", text: Binding(get: { find?.query ?? "" }, set: { find?.query = $0 }))
                .textFieldStyle(.plain).focused($findFocused)
                .onKeyPress(.return, phases: .down) { findStep($0.modifiers.contains(.shift) ? -1 : 1); return .handled }
                .onExitCommand { closeFind() }
            if !(find?.query ?? "").isEmpty {
                Text(findResult.count == 0 ? "No matches" : "\(findResult.index + 1) of \(findResult.count)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button { findStep(-1) } label: { Image(systemName: "chevron.up") }.help("Previous match (⇧⌘G or ⇧↩)").disabled(findResult.count == 0)
            Button { findStep(1) } label: { Image(systemName: "chevron.down") }.help("Next match (⌘G or ↩)").disabled(findResult.count == 0)
            Button("Done") { closeFind() }.help("Close search (Escape)")
        }
        .buttonStyle(.borderless).padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar).overlay(alignment: .bottom) { Divider() }
    }
    private func findStep(_ step: Int) {
        guard var current = find, !current.query.isEmpty else { return }
        current.step = step; current.request += 1; find = current
    }
    /// Back to the page, so its keys work again.
    private func closeFind() {
        find = nil; findResult = (0, -1)
        keyboard?.focus(.review)
    }

    /// Going to another sidebar item recreates this page; coming back shows the latest
    /// version (#233), keeping the scroll position when it stays on the same view.
    private func showLatestOnReturn() {
        guard let guide, let place = ReviewReturn.place(guide, shown: page.version, view: page.view, drafts: page.drafts), let shown = page.version else { return }
        let sameView = place.view == view, before = guide.id + "|\(shown)|" + viewKey, after = guide.id + "|\(place.version)|" + viewKey
        if sameView, memory.scrolls[after] == nil, let scroll = memory.scrolls[before] { memory.scrolls[after] = scroll }
        update { $0.version = place.version; $0.view = place.view }
    }
    private func show(_ view: ReviewView) { update { $0.view = view } }
    /// Shows another version of the guide, on the same step when it has it.
    private func showVersion(_ guide: ReviewGuide, _ number: Int) {
        update { page in
            page.version = number
            if case .step(let id) = page.view, guide.versions.first(where: { $0.number == number })?.step(id) == nil { page.view = .summary }
        }
    }

    private struct LoadKey: Equatable {
        var guide: String, version: Int?, versions: Int, replies: Int, refresh: Int, load: Set<String>
        /// Collapsed files the reviewer opened, highlighted only then, and reply commits opened (R4-3).
        var expanded: Set<String>, commits: Set<String>
        /// A remote host's checkout is read again when its host comes back.
        var online = true
        var editing = false
    }

    @ViewBuilder private func content(_ guide: ReviewGuide) -> some View {
        let key = LoadKey(guide: guide.id, version: page.version, versions: guide.versions.count,
                          replies: guide.comments.reduce(0) { $0 + $1.replies.filter { $0.authorID != "human" }.count }, refresh: refresh, load: page.loadPaths,
                          expanded: Set(page.expansion.expanded.compactMap { $0.hasPrefix("file:") ? String($0.dropFirst(5)) : $0.hasPrefix("ufile:") ? String($0.dropFirst(6)) : nil }),
                          commits: Set(page.expansion.expanded.compactMap { $0.hasPrefix("commit:") ? String($0.dropFirst(7)) : nil }),
                          online: model.canReadReviewSource, editing: inlineEdit.map { $0.version == (page.version ?? guide.latest?.number) } ?? false)
        let presentation = presentation(for: guide)
        VStack(spacing: 0) {
            header(guide, presentation)
            Divider()
            banner(guide, presentation)
            if let presentation {
                HSplitView {
                    // Both minimums together fit the narrowest middle column; at 190 + 300
                    // the page was cut off on the right in a narrow column (#226).
                    stepList(presentation)
                        .frame(minWidth: Self.stepListMinWidth, idealWidth: 240, maxWidth: 360)
                    let identity = guide.id + "|\(presentation.version.number)|" + viewKey
                    VStack(spacing: 0) {
                        if find != nil { findBar }
                        ReviewWebView(html: html(presentation), identity: identity, initialScroll: memory.scrolls[identity] ?? 0, focus: focusRequest, reveal: revealRequest, find: find,
                                      mentionHost: model, worktree: guide.worktree, media: model.reviewMediaFolder(goal.id), fetchMedia: fetchMedia, assets: attachmentFolder, insert: insertRequest, onAttachmentPaste: pasteAttachments,
                                      onFind: { findResult = ($0, $1) },
                                      onReveal: { found, reveal in revealed(found, reveal) },
                                      inlineDraft: inlineEdit?.markup.id,
                                      onLink: handle, onSelection: commentOnSelection, onKey: pressKey, onComposer: composerKey, onOpen: openBlock,
                                      onSnapshot: { snapshot in
                                          guard model.view.reviewGuide(guideID) != nil else { return }
                                          memory.scrolls[snapshot.identity] = snapshot.scroll
                                          for (id, text) in snapshot.texts where !id.hasPrefix("inline-") || id == inlineEdit?.markup.id {
                                              if id.hasPrefix("inline-") || page.drafts.contains(where: { $0.id == id }) { memory.texts[id] = text }
                                          }
                                          reportDraft()
                                      })
                    }
                    .frame(minWidth: Self.pageMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
                }
            } else {
                ContentUnavailableView("Review unavailable", systemImage: "list.bullet.rectangle", description: Text("This guide has no versions."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // Over the whole tab, not inside the split view, whose panes would be rebuilt.
        .overlay(alignment: .topTrailing) { if showKeys { shortcutsCard.padding(.top, 52).padding(.trailing, 16) } }
        // One delay across the commit and working-tree phases. Ending a fast read
        // cancels the delay without ever adding a row above the split view (#472).
        .task(id: loading) {
            showReadStatus = false
            guard loading else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            showReadStatus = true
        }
        .task(id: key) {
            // A refresh while editing the working diff can otherwise remove
            // the very rows holding the draft. Saving still checks the disk.
            guard !key.editing else { loading = false; return }
            // Keep the version shown (#194); this changes the key, so the load runs once with it.
            if page.version == nil, let latest = guide.latest?.number { update { $0.version = latest }; return }
            guard let number = guide.version(page.version)?.number else { return }
            loading = true
            let load = page.loadPaths, expanded = key.expanded, commits = key.commits
            // The last read of this version, from an earlier visit, shows until this one's (#291).
            source = shownSource(guide)
            // The host reads its checkout: this Mac's disk, or a remote host's through the host API.
            // The commit side can come first, while the working tree is scanned (#291).
            let loaded = await model.loadReviewSource(guide, version: number, load: load, expanded: expanded, commits: commits) { commitSide in
                if !Task.isCancelled { source = ReviewSource.showing(commitSide, over: source) }
            }
            guard !Task.isCancelled else { return }
            source = loaded
            loading = false
        }
    }

    /// Show the last read of this version immediately while this visit's read runs (#291).
    private func shownSource(_ guide: ReviewGuide) -> ReviewSource? {
        let number = guide.version(page.version)?.number
        if let source, source.guideID == guide.id, source.version == number { return source }
        return model.cachedReviewSource(guide, version: number)
    }
    private func presentation(for guide: ReviewGuide) -> ReviewPresentation? {
        if let shown = shownSource(guide) { return ReviewPresentation(guide: guide, source: shown) }
        return ReviewPresentation(guide: guide, version: page.version)
    }

    private var viewKey: String {
        switch view {
        case .summary: "summary"
        case .step(let id): "step-" + id
        case .unassigned: "unassigned"
        case .all: "all"
        case .comments: "comments"
        }
    }

    private func html(_ p: ReviewPresentation) -> String {
        let settings = workspaceView.state.settings
        let drafts = page.drafts.filter { $0.belongs(to: p.guide, version: p.version.number) }
        var p = p
        p.authors = authors(p.guide)
        let split = showsSideBySide
        let inline = inlineEdit.flatMap { $0.view == view && $0.version == p.version.number ? $0.markup : nil }
        let keys = ReviewPage.Keys(send: Shortcuts.keys(.send), commentMode: Shortcuts.keys(.reviewCommentMode))
        return cache.html(for: .init(guide: p.guide, loadedAt: p.readingCheckout ? nil : p.source.loadedAt, version: p.version.number, view: view, expansion: page.expansion, drafts: drafts,
                                     theme: settings.workspaceTheme, fontSize: settings.discussionTextSize, authors: p.authors, sideBySide: split, inlineEdit: inline, editedPaths: editedPaths, keys: keys)) {
            var inline = inline
            if let id = inline?.id, let text = memory.texts[id] { inline?.text = text }
            return ReviewPage.html(p, view: view, expansion: page.expansion, theme: settings.workspaceTheme, fontSize: settings.discussionTextSize, drafts: drafts, texts: memory.texts,
                            sideBySide: split, inlineEdit: inline, editedPaths: editedPaths, keys: keys)
        }
    }

    // MARK: Side-by-side diffs (#308)

    /// This Mac's choice, for every review; a remote goal's view carries it (#305).
    private var sideBySide: Bool { workspaceView.state.settings.reviewsSideBySide }
    /// Whether the page has room for two columns of code; while it isn't measured yet, it has.
    private var wideEnough: Bool {
        pageWidth == 0 || Double(pageWidth) >= ReviewSplit.minimumWidth(fontSize: workspaceView.state.settings.discussionTextSize)
    }
    /// Side by side when chosen and the page is wide enough; otherwise unified.
    private var showsSideBySide: Bool { sideBySide && wideEnough }
    /// Saved in this Mac's settings, also from a remote goal's page.
    private func setSideBySide(_ on: Bool) {
        guard let local = (model as? Coordinator) ?? RemoteHosts.shared.localModel else { NSSound.beep(); return }
        local.state.settings.reviewSideBySide = on
        local.saveUI()
    }
    /// The step list's switch between unified and side-by-side diffs.
    private var layoutToggle: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle("Side-by-side diff", isOn: Binding(get: { sideBySide }, set: { setSideBySide($0); keyboard?.focus(.review) }))
                .toggleStyle(.checkbox).controlSize(.small)
                .help("Show old code on the left and new code on the right, in every review on this Mac (s)")
            if sideBySide && !wideEnough {
                Text("Too narrow here, so diffs are unified. Widen the window to see them side by side.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    /// Short names for the agents in a guide's threads (round 4): their role on
    /// this goal and model, "Lead · claude-opus-5-5", not the conversation title.
    private func authors(_ guide: ReviewGuide) -> [String: String] {
        let ids = Set(guide.comments.flatMap { [$0.authorID] + $0.replies.map(\.authorID) } + guide.versions.map(\.authorID)).subtracting(["human"])
        var labels: [String: String] = [:]
        for id in ids {
            guard let session = workspaceView.session(id) else { continue }
            let role = session.coordinatorGoalID == guide.goalID ? "Lead" : session.manager ? "Manager" : "Worker"
            let name = session.modelChoice?.model ?? session.lastModelUsed
            labels[id] = role + (name.map { $0.isEmpty ? "" : " · " + $0 } ?? "")
        }
        return labels
    }

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Review keys").font(.headline)
                Spacer()
                Button { showKeys = false } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Close (Esc" + (Shortcuts.keys(.reviewKeys).map { " or " + $0 } ?? "") + ")")
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                ForEach(ReviewShortcuts.list, id: \.text) { item in
                    GridRow {
                        Text(item.keys).font(.system(.callout, design: .monospaced)).foregroundStyle(theme.accentColor)
                        Text(item.text).font(.callout)
                    }
                }
            }
            Text("Keys work while the page has focus, not while you type in a comment box. Change them in Settings → Keyboard Shortcuts.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(width: 400)
        .background(theme.raisedColor, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.borderColor))
        .shadow(radius: 8)
    }

    // MARK: Header and banner

    private func header(_ guide: ReviewGuide, _ p: ReviewPresentation?) -> some View {
        HStack(spacing: 10) {
            // The window's title names the review (#309), so the header starts at its version,
            // then the checkout and branch the window's title no longer shows (#320).
            if let p {
                Menu {
                    ForEach(guide.versions.reversed(), id: \.number) { version in
                        Button("Version \(version.number)" + (version.number == guide.latest?.number ? " (latest)" : "") + " · " + version.createdAt.formatted(date: .abbreviated, time: .shortened)) {
                            showVersion(guide, version.number)
                        }
                    }
                } label: { Text("Guide v\(p.version.number)") }
                    .tint(theme.usesDimLightControls ? theme.linkColor : theme.accentColor)
                    .fixedSize().help("Earlier versions of this guide")
                // Code and test lines apart (#448), the total and the method on hover.
                Text(ReviewGuide.checkout(worktree: guide.worktree, branch: p.version.branch) + " · base \(p.version.base.prefix(7)) … head \(p.source.head.prefix(7))" + (p.hasDiff ? " · " + p.lineSplit.text : ""))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help("The guide's diff runs from \(p.version.base) to \(p.source.head), in \(guide.worktree)" + (p.hasDiff ? ".\n" + p.lineSplit.detail + "\n" + ReviewLineSplit.method : ""))
                    .contextMenu { FinderReveal.button(FinderReveal.path(guide.worktree, remote: model.view.isRemote)) }
            }
            if let pr = guide.pullRequest, let url = LedgerMarkdown.linkURL(pr.url) {
                // Someone else's PR (#195): the lead reviews it and doesn't change its code.
                Button("PR #\(pr.number)") { LocalLinks.open(url) }
                    .buttonStyle(.link).labelStyle(.titleOnly).fixedSize()
                    .help("Reviewing someone else's pull request: \(pr.url). The lead comments and doesn't change its code.")
            }
            Spacer()
            if loading, showReadStatus, let p {
                Text(Self.readStatus(p)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Button { showKeys.toggle() } label: { Label("Keys", systemImage: "keyboard") }
                .help("Keyboard shortcuts for reviewing (?)")
            Button { memory.pullRequestChecks[checkout(guide)] = nil; refresh += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Read the checkout again to find new commits and uncommitted changes")
            if let host = model as? RemoteHost {
                Button("Open in VS Code") {
                    notice = RemoteVSCode.open(host, path: guide.worktree, directory: true)
                    restorable = false
                }
                .fixedSize().help("Open this checkout on \(host.config.name)")
                // The checkout is on the remote host: its path, to copy, instead of Fetch.
                Text(guide.worktree).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .textSelection(.enabled).frame(maxWidth: 240, alignment: .trailing)
                    .help("This checkout is on \(p?.source.remoteHost ?? "the remote host") at \(guide.worktree). Use Open in VS Code to open the remote checkout.")
            } else {
                Button { fetch(guide) } label: { Label("Fetch", systemImage: "arrow.down.circle") }
                    .help(guide.pullRequest.map { "Fetch PR #\($0.number)'s new commits and move this checkout to them (only when it is detached and has no uncommitted changes). The page then counts the commits since this guide version." }
                          ?? "Fetch the branch's upstream and say whether it has commits this checkout doesn't. The checkout isn't changed.")
                    .disabled(fetching)
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    static func readStatus(_ p: ReviewPresentation) -> String {
        if p.checkingWorkingTree { return "Checking for uncommitted changes…" }
        if p.hasDiff { return "Refreshing checkout… Last read at \(p.source.loadedAt.formatted(date: .omitted, time: .shortened))" }
        return "Reading checkout…"
    }

    @ViewBuilder private func banner(_ guide: ReviewGuide, _ p: ReviewPresentation?) -> some View {
        let lines = bannerLines(guide, p)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lines.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: lines[i].warning ? "exclamationmark.triangle.fill" : "info.circle").foregroundStyle(lines[i].warning ? theme.attentionColor : .secondary)
                        Text(lines[i].text).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if lines[i].action == .update, let p {
                            Button("Update guide") { askForUpdate(guide, p) }
                                .help("Asks the goal's lead to write a new version of this guide for the code as it is now. This page keeps showing v\(p.version.number) until you open the new one.")
                        } else if lines[i].action == .latest, let latest = guide.latest {
                            Button("Show v\(latest.number)") { showVersion(guide, latest.number) }
                                .help("Steps whose code you viewed and that didn't change stay viewed")
                        } else if lines[i].action == .dismiss {
                            if restorable { Button("Restore") { restoreDiscarded() } }
                            Button("OK") { notice = nil; restorable = false }
                        }
                    }
                }
            }
            .font(.callout).padding(.horizontal, 16).padding(.vertical, 8)
            .background(theme.surfaceColor)
            .overlay(alignment: .bottom) { Divider() }
        }
    }
    private enum BannerAction { case none, update, latest, dismiss }
    private func bannerLines(_ guide: ReviewGuide, _ p: ReviewPresentation?) -> [(text: String, warning: Bool, action: BannerAction)] {
        var lines: [(String, Bool, BannerAction)] = []
        if let notice { lines.append((notice, false, .dismiss)) }
        guard let p else { return lines }
        if let error = p.source.error { lines.append(("ymux couldn't read the checkout: " + error, true, .none)); return lines }
        for note in p.source.notes { lines.append((note, true, .none)) }
        if !p.source.isLatest, let latest = guide.latest {
            // A newer version waits for the reviewer instead of replacing the page (#194).
            lines.append(("Guide v\(latest.number) is the latest (head \(latest.head.prefix(7))); you're viewing v\(p.version.number).", false, .latest))
            return lines
        }
        let asked = guide.updateRequestedAt.map { " Asked the lead to update it at " + $0.formatted(date: .omitted, time: .shortened) + "." } ?? ""
        if let behind = p.behindText {
            lines.append((behind + asked, false, asked.isEmpty ? .update : .none))
            return lines
        }
        var parts: [String] = []
        if p.drifted { parts.append("The code changed since guide v\(p.version.number) (head \(p.version.head.prefix(7)) → \(p.source.head.prefix(7)))") }
        let unassigned = p.unassignedLineCount
        if unassigned > 0 { parts.append("\(unassigned) changed line\(unassigned == 1 ? " is" : "s are") in no step") }
        if p.uncommittedFileCount > 0 { parts.append("\(p.uncommittedFileCount) file\(p.uncommittedFileCount == 1 ? " has" : "s have") uncommitted changes") }
        if !parts.isEmpty {
            lines.append((parts.joined(separator: "; ") + ". They're under Unassigned." + asked, true, asked.isEmpty ? .update : .none))
        }
        return lines
    }

    private func askForUpdate(_ guide: ReviewGuide, _ p: ReviewPresentation) {
        let guideID = guide.id, text = p.updateDetail.joined(separator: "\n")
        Task {
            do { try await model.requestReviewGuideUpdate(guideID: guideID, detail: text) } catch { notice = error.localizedDescription }
        }
    }

    private func fetch(_ guide: ReviewGuide) {
        fetching = true
        Task {
            let result = await Task.detached { Result { try guide.fetch() } }.value
            fetching = false
            switch result {
            case .success(let text): notice = text
            case .failure(let failure): notice = "Fetch failed: " + failure.localizedDescription
            }
            restorable = false
            refresh += 1
        }
    }

    static func name(_ guide: ReviewGuide) -> String { guide.name }

    // MARK: Step list

    private func stepList(_ p: ReviewPresentation) -> some View {
        let checkout = checkout(p.guide)
        let head = p.source.checkoutHead ?? p.source.head
        let canCheck = p.hasDiff && model.supportsReviewPullRequest && model.canReadReviewSource && p.guide.pullRequest == nil
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // First, so replies are one click from wherever the page was left (#247).
                    let unsent = page.drafts.filter { !$0.inThread && $0.belongs(to: p.guide, version: p.version.number) }.count
                    listRow(selected: view == .comments, title: p.commentsRowTitle(unsent: unsent), number: nil, viewed: nil, changed: false, comments: 0, toggle: nil) { showComments() }
                    Divider().padding(.vertical, 8)
                    listRow(selected: view == .summary, title: "Summary", number: nil, viewed: p.summaryViewed, changed: false, comments: p.summaryOpenComments,
                            toggle: { setViewed(p.guide, "summary", p.summaryViewed ? nil : p.summaryFingerprint) }) { show(.summary) }
                    ForEach(p.steps, id: \.step.id) { step in
                        listRow(selected: view == .step(step.step.id), title: step.step.title, number: step.number, viewed: step.viewed, changed: step.changed || step.lost > 0,
                                comments: step.openComments, toggle: step.canMarkViewed ? { setViewed(p.guide, step.step.id, step.viewed ? nil : step.fingerprint) } : nil) { show(.step(step.step.id)) }
                    }
                    let unassigned = p.assignment.unassigned.count + p.uncommittedFileCount
                    if unassigned > 0 || view == .unassigned {
                        listRow(selected: view == .unassigned, title: unassigned > 0 ? "Unassigned (\(unassigned))" : "Unassigned",
                                number: nil, viewed: nil, changed: unassigned > 0, comments: 0, toggle: nil) { show(.unassigned) }
                    }
                    threadList(p)
                    Divider().padding(.vertical, 8)
                    listRow(selected: view == .all, title: p.hasDiff ? "All files (\(p.source.diff.files.count))" : "All files",
                            number: nil, viewed: nil, changed: false, comments: 0, toggle: nil) { show(.all) }
                    let inferred = model.supportsReviewPullRequest ? memory.pullRequests[checkout] : nil
                    if let pr = p.guide.pullRequest ?? inferred, let url = LedgerMarkdown.linkURL(pr.url) {
                        Button { LocalLinks.open(url) } label: {
                            Text("PR: \(pr.label)").lineLimit(2).multilineTextAlignment(.leading).foregroundStyle(theme.linkColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 7)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(pr.url)
                        .accessibilityAddTraits(.isLink)
                    }
                    if p.hasDiff {
                        Text("Viewed \(p.viewedCount) of \(p.steps.count) steps").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 10)
                    }
                    Text("Press ? for keys").font(.caption).foregroundStyle(.tertiary).padding(.horizontal, 10)
                }
                .padding(8)
            }
            // Below the list, so it stays in view however many steps there are.
            postPanel(p, pullRequest: p.guide.pullRequest ?? (model.supportsReviewPullRequest ? memory.pullRequests[checkout] : nil))
            Divider()
            layoutToggle
        }
        .background(theme.sidebarColor)
        .task(id: "\(checkout.hostID ?? "")|\(checkout.path)|\(head)|\(refresh)|\(canCheck)") {
            if canCheck { await findPullRequest(p.guide, checkout: checkout, head: head) }
        }
    }

    // MARK: Comments to post (#452)

    @ViewBuilder private func postPanel(_ p: ReviewPresentation, pullRequest: ReviewPullRequest?) -> some View {
        let toPost = Coordinator.commentsToPost(p.guide), state = memory.posts[p.guide.id]
        if !toPost.isEmpty || state != nil {
            Divider()
            ReviewPostPanel(count: toPost.count, proofreading: toPost.filter { $0.proofreadPending() }.count, pullRequest: pullRequest?.label, state: state,
                            sendingProofread: memory.proofreadsSending.contains(p.guide.id), unavailable: model.reviewPostUnavailable,
                            proofread: { proofread(p.guide.id, []) }, post: { preparePost(p.guide.id) }, dismiss: { memory.posts[p.guide.id] = nil })
        }
    }
    /// Reads the pull request and shows what Post would send; nothing is posted until confirmed.
    private func preparePost(_ guideID: String) {
        guard memory.posts[guideID]?.busy != true else { return }
        memory.posts[guideID] = .checking
        let model = model, memory = memory
        Task {
            do {
                let plan = try await model.prepareReviewPost(guideID: guideID)
                memory.posts[guideID] = nil
                memory.postPlans[guideID] = ShownReviewPostPlan(plan: plan)
            } catch { memory.posts[guideID] = .failed(error.localizedDescription) }
        }
    }
    private func confirmPost(_ plan: ReviewPostPlan) {
        let guideID = plan.guideID, model = model, memory = memory
        memory.postPlans[guideID] = nil
        memory.posts[guideID] = .posting(plan.items.count)
        Task {
            do {
                let result = try await model.postReviewComments(plan)
                memory.posts[guideID] = .posted(count: plan.items.count, url: result.url, found: result.found)
            } catch { memory.posts[guideID] = .failed(error.localizedDescription) }
        }
    }
    /// Asks the lead to proofread comments to post, all of them for an empty list.
    private func proofread(_ guideID: String, _ commentIDs: [String]) {
        guard !memory.proofreadsSending.contains(guideID) else { return }
        memory.proofreadsSending.insert(guideID)
        let model = model, memory = memory
        Task {
            defer { memory.proofreadsSending.remove(guideID) }
            do { try await model.requestReviewProofread(guideID: guideID, commentIDs: commentIDs) }
            catch { notice = error.localizedDescription; restorable = false }
        }
    }

    private func checkout(_ guide: ReviewGuide) -> ReviewMemory.Checkout {
        let remote = model as? RemoteHost
        return ReviewMemory.Checkout(hostID: remote?.hello?.hostID ?? remote?.config.id, path: guide.worktree)
    }

    /// Asks the host at most every five minutes for one checkout head. Refresh
    /// clears the check time; a failed lookup leaves the last known link in place.
    private func findPullRequest(_ guide: ReviewGuide, checkout: ReviewMemory.Checkout, head: String) async {
        if let last = memory.pullRequestChecks[checkout], last.head == head, Date().timeIntervalSince(last.at) < 300 { return }
        let ticket = UUID()
        memory.pullRequestChecks[checkout] = (head, Date(), ticket)
        do {
            let found = try await model.inferredReviewPullRequest(guide)
            guard memory.pullRequestChecks[checkout]?.ticket == ticket else { return }
            if memory.pullRequests[checkout] != found { memory.pullRequests[checkout] = found }
        } catch { return }
    }

    private func listRow(selected: Bool, title: String, number: Int?, viewed: Bool?, changed: Bool, comments: Int, toggle: (() -> Void)?, open: @escaping () -> Void) -> some View {
        // The page takes focus, so its keys ([ ] v j k …) carry on from the row picked (#198).
        func select() { open(); keyboard?.focus(.review) }
        return Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let number { Text("\(number)").monospacedDigit().foregroundStyle(.secondary) }
                Text(title).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if changed { Circle().fill(theme.attentionColor).frame(width: 6, height: 6).help("Changed since the guide or since you viewed it") }
                if comments > 0 { Label("\(comments)", systemImage: "text.bubble").labelStyle(.titleAndIcon).font(.caption).foregroundStyle(theme.attentionColor).help("\(comments) open comment\(comments == 1 ? "" : "s")") }
            }
            .padding(.leading, viewed == nil ? 0 : 20)
            .padding(.horizontal, 8).padding(.vertical, 7)
            .background {
                if selected { RoundedRectangle(cornerRadius: 6).fill(theme.selectionColor) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(number.map { "Step \($0): \(title)" } ?? title)
        .overlay(alignment: .topLeading) {
            ReviewViewedControl(viewed: viewed, number: number, toggle: toggle)
                .padding(.leading, 6).padding(.top, 6)
        }
    }

    /// The shown step's (or the summary's) comment threads, to jump to (#204). Resolved
    /// ones are listed too, dimmed with a check; opening one unfolds it.
    @ViewBuilder private func threadList(_ p: ReviewPresentation) -> some View {
        let threads = p.threads(on: view)
        if !threads.isEmpty {
            Divider().padding(.vertical, 8)
            Text(view == .summary ? "Comments on the summary" : "Comments on this step").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.bottom, 2)
            ForEach(threads, id: \.comment.id) { thread in threadRow(thread, p) }
        }
    }
    private func threadRow(_ thread: ReviewPresentation.PlacedComment, _ p: ReviewPresentation) -> some View {
        let comment = thread.comment, resolved = comment.status == .resolved
        let first = comment.body.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        let opening = GoalMentionHosts.shared.titles(in: first, on: model)
        let symbol = resolved ? "checkmark.circle" : comment.status == .asked ? "questionmark.bubble" : comment.status == .held ? "tray.and.arrow.up" : "text.bubble"
        let tint: Color = resolved || comment.status == .held ? .secondary : comment.status == .asked ? theme.attentionColor : theme.accentColor
        let state = comment.postedAt != nil ? "Posted" : comment.dismissedAt != nil ? "Dismissed" : comment.held == true && resolved ? "Not posted" : ReviewPage.statusLabel(comment.status, heading: false)
        return Button { jump(to: thread, in: p) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: symbol).foregroundStyle(tint).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(p.place(of: thread) + (comment.replies.isEmpty ? "" : " · \(comment.replies.count) repl\(comment.replies.count == 1 ? "y" : "ies")"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text(opening).lineLimit(2).multilineTextAlignment(.leading).foregroundStyle(resolved ? .secondary : .primary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(state + (comment.isAgent ? " · from the agent" : ""))
        .accessibilityLabel("\(state) comment, \(p.place(of: thread)): \(opening)")
    }

    /// Scrolls the page to a thread and highlights it. A resolved thread opens, and so does
    /// a collapsed file it is in; an outdated one's folded section opens on the page.
    private func jump(to thread: ReviewPresentation.PlacedComment, in p: ReviewPresentation) {
        // Comments' place link comes from another page; the step list's threads are on this one.
        let target = p.threads(on: view).contains { $0.comment.id == thread.comment.id } ? nil : p.view(showing: thread)
        update { page in
            if let target { page.view = target }
            if thread.comment.status == .resolved { page.expansion.expanded.insert(ReviewPage.threadKey(thread.comment.id)) }
            if !thread.outdated, let path = thread.path { page.expansion.expanded.insert("file:" + path) }
        }
        revealRequest = ReviewReveal(comment: thread.comment.id)
        keyboard?.focus(.review)
    }

    /// Comments from its top, where the latest replies are (#247). Back returns to where it was left.
    private func showComments() {
        show(.comments)
        revealRequest = ReviewReveal(top: true)
    }

    private func setViewed(_ guide: ReviewGuide, _ stepID: String, _ fingerprint: String?) {
        run { try model.setReviewStepViewed(guideID: guide.id, stepID: stepID, fingerprint: fingerprint) }
    }

    // MARK: Keys

    private var presentation: ReviewPresentation? {
        guide.flatMap { presentation(for: $0) }
    }
    /// An action's key that the web view leaves to the page; nil is Esc.
    private func pressKey(_ key: ShortcutAction?) {
        switch key {
        case .reviewKeys: showKeys.toggle(); return
        case nil: showKeys = false; return
        case .reviewSideBySide: setSideBySide(!sideBySide); return
        default: break
        }
        guard let p = presentation else { NSSound.beep(); return }
        let order = p.keyOrder
        switch key {
        case .reviewNext, .reviewPrevious:
            let forward = key == .reviewNext
            let next = order.firstIndex(of: view).map { $0 + (forward ? 1 : -1) } ?? (forward ? 0 : order.count - 1)
            guard order.indices.contains(next) else { NSSound.beep(); return }
            show(order[next])
        case .reviewViewed:
            switch view {
            case .summary: if !p.summaryViewed { setViewed(p.guide, "summary", p.summaryFingerprint) }
            case .step(let id):
                guard let step = p.stepState(id), step.canMarkViewed else { NSSound.beep(); return }
                if !step.viewed { setViewed(p.guide, id, step.fingerprint) }
            default: NSSound.beep(); return
            }
            if let i = order.firstIndex(of: view), i + 1 < order.count { show(order[i + 1]) }
        default: break
        }
    }

    /// o: the highlighted block, or the first, in the editor last used from a review.
    private func openBlock(_ path: String, _ line: Int) {
        guard let guide else { return }
        openEditor(folder: guide.worktree, path: path, line: line, editor: memory.editor)
    }

    private func openFileEdit(_ p: ReviewPresentation, path: String, line: Int?, working: Bool) {
        guard !openingFile, fileEdit == nil, inlineEdit == nil, let owner = model as? Coordinator,
              let file = (working ? p.source.uncommitted?.files : p.source.diff.files)?.first(where: { $0.path == path }),
              p.fileEditUnavailable(file) == nil else { return }
        let context = line.flatMap { p.fileEditContext(path: path, line: $0, working: working) }
        openingFile = true
        Task {
            defer { openingFile = false }
            do {
                let edit = try await owner.openReviewFile(guideID: guideID, path: path, line: line, context: context)
                fileEdit = OpenFileEdit(edit: edit, owner: owner)
            } catch { notice = error.localizedDescription; restorable = false }
        }
    }

    private func openInlineEdit(_ p: ReviewPresentation, path: String, line: Int, section: String, working: Bool) {
        guard !openingFile, fileEdit == nil, inlineEdit == nil, let owner = model as? Coordinator,
              let file = (working ? p.source.uncommitted?.files : p.source.diff.files)?.first(where: { $0.path == path }),
              p.fileEditUnavailable(file) == nil,
              let target = p.fileInlineEditTarget(file, line: line, working: working) else { return }
        let shown = view
        openingFile = true
        Task {
            defer { openingFile = false }
            do {
                let edit = try await owner.openReviewFileRange(guideID: guideID, path: path, target: target)
                guard view == shown, presentation?.version.number == p.version.number, let lines = edit.lines else { return }
                let id = "inline-" + UUID().uuidString
                var remaining = (edit.line ?? lines.lowerBound) - lines.lowerBound
                var caret = 0
                for codeUnit in edit.text.utf16 {
                    if remaining == 0 { break }
                    caret += 1
                    if codeUnit == 10 { remaining -= 1 }
                }
                inlineEdit = OpenInlineEdit(edit: edit, owner: owner, view: shown, version: p.version.number,
                    markup: .init(id: id, section: section, path: path, sourceLines: target.lines, diskLines: lines, caret: caret,
                                  text: edit.text, busy: false, conflict: false, problem: nil))
                focusRequest = ReviewFocusRequest(draft: id)
            } catch { notice = error.localizedDescription; restorable = false }
        }
    }

    private func inlineAction(_ action: String, id: String, text: String) {
        guard let opened = inlineEdit, opened.markup.id == id, !opened.markup.busy else { return }
        if let discard = InlineDiscard(rawValue: action == "cancel" ? "cancelhunk" : action) {
            if opened.edit.isChanged(text) { discardInline = discard }
            else { finishInline(discard) }
            return
        }
        guard action == "save" || action == "savehunk", !opened.markup.conflict else { return }
        guard opened.edit.isChanged(text) else { closeInline(); return }
        memory.texts[id] = text
        inlineEdit?.markup.text = text
        inlineEdit?.markup.busy = true
        inlineEdit?.markup.problem = nil
        Task {
            do {
                switch try await opened.owner.saveReviewFile(opened.edit, text: text) {
                case .unchanged: closeInline()
                case .saved(let error):
                    closeInline()
                    didSaveFile(opened.edit.path, notificationError: error)
                case .rangeConflict, .conflict:
                    inlineEdit?.markup.conflict = true
                    inlineEdit?.markup.problem = "The file changed on disk. Reload the diff to edit its current lines."
                }
            } catch { inlineEdit?.markup.problem = error.localizedDescription }
            inlineEdit?.markup.busy = false
        }
    }

    private func finishInline(_ action: InlineDiscard) {
        guard let opened = inlineEdit else { return }
        switch action {
        case .cancelhunk: closeInline()
        case .reloadhunk:
            editedPaths.insert(opened.edit.path)
            closeInline()
            refresh += 1
        case .wholehunk:
            guard !openingFile else { return }
            openingFile = true
            Task {
                defer { openingFile = false }
                do {
                    let edit = try await opened.owner.openReviewFile(guideID: guideID, path: opened.edit.path, line: opened.edit.line)
                    guard inlineEdit?.markup.id == opened.markup.id else { return }
                    closeInline()
                    fileEdit = OpenFileEdit(edit: edit, owner: opened.owner)
                } catch { inlineEdit?.markup.problem = error.localizedDescription }
            }
        }
    }

    private func closeInline() {
        guard let id = inlineEdit?.markup.id else { return }
        inlineEdit = nil
        memory.texts.removeValue(forKey: id)
        if focusRequest?.draft == id { focusRequest = nil }
    }

    private func didSaveFile(_ path: String, notificationError: String?) {
        editedPaths.insert(path)
        refresh += 1
        if let notificationError {
            notice = "Saved \(path). Couldn't confirm the lead notification was recorded: " + notificationError
            restorable = false
        }
    }

    // MARK: Page links and comments

    private func handle(_ url: URL) {
        if ReviewLinks.open(url) { return }
        // A file the reviewer attached to a comment (#256), as in the discussion.
        if let folder = attachmentFolder, let file = LedgerMarkdown.attachmentFile(url, directory: folder) { NSWorkspace.shared.open(file); return }
        guard let (operation, values) = ReviewPage.action(url) else {
            if let safe = LedgerMarkdown.clickedLink(url) { LocalLinks.openGoalLink(safe, model: model, goalID: goal.id) }
            return
        }
        guard let guide, let p = presentation else { return }
        switch operation {
        case "view":
            if let step = values["step"] { show(.step(step)) }
            else { show(["unassigned": .unassigned, "all": .all, "comments": .comments][values["name"] ?? ""] ?? .summary) }
        case "viewed":
            guard let id = values["step"] else { return }
            let step = p.stepState(id)
            guard id == "summary" || step?.canMarkViewed == true else { return }
            let fingerprint = id == "summary" ? p.summaryFingerprint : step?.fingerprint
            setViewed(guide, id, values["on"] == "1" ? fingerprint : nil)
            if let next = values["next"] { show(.step(next)) }
        case "version":
            if let number = Int(values["n"] ?? ""), guide.versions.contains(where: { $0.number == number }) { showVersion(guide, number) }
        case "gap":
            guard let key = values["k"] else { return }
            if values["on"] == "0" { update { $0.expansion.gaps.remove(key) } }
            else {
                // Explicit expansion keeps the reviewer's current place even
                // if a recent code or comment link is still eligible to scroll.
                revealRequest = nil
                update { $0.expansion.gaps.insert(key) }
            }
        case "whole": if let key = values["f"] { update { if values["on"] == "0" { $0.expansion.wholeFiles.remove(key) } else { $0.expansion.wholeFiles.insert(key) } } }
        case "unfold": if let key = values["k"] { update { $0.expansion.unfolded.insert(key) } }
        case "goto":
            guard let path = values["path"], let line = Int(values["line"] ?? "") else { return }
            goTo(p, path: path, lines: line...max(line, Int(values["end"] ?? "") ?? line))
        case "thread":
            if let placed = p.comments.first(where: { $0.comment.id == values["c"] }) { jump(to: placed, in: p) }
        case "expand":
            // A collapsed file or units (round 4); on=0 collapses them again.
            guard let keys = values["k"]?.split(separator: ",").map(String.init), !keys.isEmpty else { return }
            update { if values["on"] == "0" { $0.expansion.expanded.subtract(keys) } else { $0.expansion.expanded.formUnion(keys) } }
        case "load": if let path = values["path"] { update { $0.loadPaths.insert(path) } }
        case "edithunk":
            if let path = values["path"], let section = values["k"], let line = values["line"].flatMap(Int.init) {
                openInlineEdit(p, path: path, line: line, section: section, working: values["working"] == "1")
            }
        case "editfile":
            if let path = values["path"] { openFileEdit(p, path: path, line: values["line"].flatMap(Int.init), working: values["working"] == "1") }
        case "open":
            guard let path = values["path"], let editor = values["editor"] else { return }
            let line = values["line"].flatMap(Int.init) ?? 1
            if editor == "copy" { copyPath(folder: guide.worktree, path: path, line: line); return }
            if editor == "remote-code" {
                guard let host = model as? RemoteHost, !path.hasPrefix("/") else { return }
                let file = (guide.worktree as NSString).appendingPathComponent(path)
                notice = RemoteVSCode.open(host, path: file, line: line)
                restorable = false
                return
            }
            guard ["idea", "code"].contains(editor) else { return }
            memory.editor = editor
            openEditor(folder: guide.worktree, path: path, line: line, editor: editor)
        case "line":
            guard let path = values["path"] else { return }
            let new = Int(values["n"] ?? ""), old = Int(values["o"] ?? "")
            // One line; for several, the reviewer selects them and presses C. (A shift-click
            // can't extend this: WebKit takes it to extend the text selection and never follows the link.)
            guard let line = new ?? old else { return }
            startLineComment(p, path: path, side: new != nil ? "new" : "old", range: line...line, context: Int(values["x"] ?? ""))
        case "text":
            // A content step's block (#417): its source lines.
            guard let id = values["step"], let start = Int(values["s"] ?? ""), let end = Int(values["e"] ?? "") else { return }
            startTextComment(p, step: id, range: start...max(start, end))
        case "stepcomment":
            guard let id = values["step"], let step = p.stepState(id) else { return }
            addDraft(ReviewDraft(guideID: p.guide.id, target: .step(id), stepID: id, version: p.version.number, title: "Comment on step \(step.number): \(step.step.title)", excerpt: ""))
        case "summarycomment":
            addDraft(ReviewDraft(guideID: p.guide.id, target: .summary, version: p.version.number, title: "Comment on the summary", excerpt: ""))
        case "reply":
            guard let id = values["c"], let placed = p.comments.first(where: { $0.comment.id == id }) else { return }
            let excerpt = placed.comment.anchor?.isText == true ? placed.comment.anchor!.lines.joined(separator: "\n")
                : placed.range.map { ReviewPage.excerpt(p, path: placed.path ?? "", side: placed.comment.anchor?.side ?? "new", range: $0) } ?? ""
            addDraft(ReviewDraft(guideID: p.guide.id, target: .reply(id), version: p.version.number, title: "Reply", excerpt: excerpt))
        case "edit":
            // The text to post (#285): the reviewer's kept comment, or their wording for an adopted agent comment.
            guard let id = values["c"], let comment = guide.comment(id) else { return }
            guard comment.canEditForPosting else { notice = "That comment isn't waiting to be posted any more, so it can't be edited."; restorable = false; return }
            let draft = ReviewDraft(guideID: guide.id, target: .edit(id), version: p.version.number,
                                    title: comment.isAgent ? "Edit what will be posted · the agent's comment stays as it wrote it" : "Edit your comment to post", excerpt: "")
            if !page.drafts.contains(where: { $0.target == draft.target && $0.guideID == draft.guideID && $0.version == draft.version }) { memory.texts[draft.id] = comment.textToPost }
            addDraft(draft)
        case "delete":
            guard let id = values["c"], let comment = guide.comment(id) else { return }
            guard comment.canDelete else { notice = "Only your comments kept to post can be deleted."; restorable = false; return }
            deletingComment = (guide.id, comment)
        case "post":
            // The box's send link; the web view read its text (`onComposer`), so this is only a fallback.
            guard let id = values["d"] else { return }
            post(id, text: memory.texts[id] ?? "")
        case "cancel": if let id = values["d"] { cancel(id, text: memory.texts[id] ?? "") }
        case "attach":
            guard let id = values["d"], page.drafts.contains(where: { $0.id == id && !$0.posting }) else { return }
            attachDraft = id; attaching = true
        case "keep":
            // The comment box's switch (#212): send to the lead, or keep to post later.
            if let id = values["d"] { setCommentMode(id, keep: values["on"] == "1") }
        case "proofread":
            guard let id = values["c"] else { return }
            proofread(guide.id, [id])
        case "sendkept":
            guard let id = values["c"] else { return }
            let guideID = guide.id, model = model
            Task {
                do { try await model.sendKeptReviewComment(guideID: guideID, commentID: id) }
                catch { notice = error.localizedDescription; restorable = false }
            }
        case "resolve":
            guard let id = values["c"] else { return }
            // Resolving folds the thread again, even if the reviewer had opened it (#201).
            if values["on"] == "1" { update { $0.expansion.expanded.remove(ReviewPage.threadKey(id)) } }
            run { try model.setReviewCommentResolved(guideID: guide.id, commentID: id, resolved: values["on"] == "1") }
        case "adopt":
            guard let id = values["c"] else { return }
            run { try model.setReviewCommentAdopted(guideID: guide.id, commentID: id, adopted: values["on"] == "1") }
        case "dismiss":
            guard let id = values["c"] else { return }
            update { $0.expansion.expanded.remove(ReviewPage.threadKey(id)) }
            run { try model.dismissReviewComment(guideID: guide.id, commentID: id) }
        default: break
        }
    }

    /// A link to code in the agent's text (round 4): the step whose changed lines
    /// they are, or that shows them beside its changes, else All files with the
    /// whole file; a file outside the diff opens in the editor last used.
    private func goTo(_ p: ReviewPresentation, path: String, lines: ClosedRange<Int>) {
        guard let guide else { return }
        // Checked again: the link came from the page.
        guard let target = ReviewPage.codeTarget("\(path):\(lines.lowerBound)-\(lines.upperBound)", p, needsLine: true) else {
            notice = "ymux doesn't open \(path): it isn't a file in this checkout."; restorable = false; return
        }
        let reveal = ReviewReveal(path: target.path, lines: target.start...target.end)
        if let f = p.source.diff.files.firstIndex(where: { $0.path == target.path }) {
            let file = p.source.diff.files[f], rows = file.rows(newLines: p.source.contents[file.path])
            let hits = rows.indices.filter { rows[$0].kind != .removed && rows[$0].newLine.map(reveal.lines.contains) == true }
            var destination = ReviewView.all
            if let changed = hits.first(where: { rows[$0].kind == .added }) {
                destination = p.step(of: rows[changed]).map { .step(p.steps[$0].step.id) } ?? .unassigned
            } else if let first = hits.first, let last = hits.last {
                // Unchanged lines a step shows around its changes.
                let near = rows.indices.filter { rows[$0].kind != .context && $0 >= first - ReviewPage.contextLines && $0 <= last + ReviewPage.contextLines }
                if let owner = near.lazy.compactMap({ p.step(of: rows[$0]) }).first { destination = .step(p.steps[owner].step.id) }
            }
            let collapsed = ReviewCollapsing.automatic(file.path) != nil || (!file.units.isEmpty && file.units.allSatisfy { p.collapsedUnits[$0] != nil })
            update { page in
                page.view = destination
                // The lines show whatever folds them (R4-9).
                page.expansion.targets = ["c:" + file.path: reveal.lines]
                if collapsed { page.expansion.expanded.insert("file:" + file.path) }
            }
            revealRequest = reveal
        } else if let file = p.source.uncommitted?.files.first(where: { $0.path == target.path }) {
            update { page in
                page.view = .unassigned
                page.expansion.targets = ["u:" + file.path: reveal.lines]
                if ReviewCollapsing.automatic(file.path) != nil { page.expansion.expanded.insert("ufile:" + file.path) }
                if file.unloadedLines != nil { page.loadPaths.insert(file.path) }
            }
            revealRequest = reveal
        } else {
            openEditor(folder: guide.worktree, path: target.path, line: target.start, editor: memory.editor)
        }
    }

    /// Whether the page showed the lines a link asked for; it says so when it didn't (R4-9).
    private func revealed(_ found: Bool, _ reveal: ReviewReveal) {
        if reveal.comment != nil {
            let missing = "That comment isn't on this page."
            if !found { notice = missing; restorable = false } else if notice == missing { notice = nil }
            return
        }
        let missing = "Line \(reveal.lines.lowerBound) of \(reveal.path) isn't on this page (it may not be in this version, or not a line the file has)."
        if !found { notice = missing; restorable = false } else if notice == missing { notice = nil }
    }

    /// The goal's discussion folder, where comment boxes keep pasted and attached files (#256).
    private var attachmentFolder: URL? { model.goalLedgerURL(goal.id)?.deletingLastPathComponent() }
    /// Attachments pasted into comment box `id`, stored as a discussion reply's are.
    private func pasteAttachments(_ paste: EditorPaste, _ id: String) throws -> String? {
        do {
            let markdown = try model.importGoalLedgerPasteboard(goal.id, pasteboard: paste.board, reply: paste.reply)
            setDraftError(id, nil)
            return markdown
        } catch { setDraftError(id, error.localizedDescription); throw error }
    }
    /// A comment box's error line; changing it redraws the page, so only when it changes.
    private func setDraftError(_ id: String, _ error: String?) {
        guard let draft = page.drafts.first(where: { $0.id == id }), draft.error != error else { return }
        update { page in if let i = page.drafts.firstIndex(where: { $0.id == id }) { page.drafts[i].error = error } }
    }

    private func setCommentMode(_ id: String, keep: Bool? = nil) {
        guard let i = page.drafts.firstIndex(where: { $0.id == id }),
              !page.drafts[i].inThread, !page.drafts[i].posting else { return }
        update { page in
            page.drafts[i].keep = keep ?? !page.drafts[i].keep
            page.drafts[i].error = nil
        }
        // A click returns focus to the text. The keyboard already focused the
        // box, so reload can restore its text and selection from the snapshot.
        if keep != nil { focusRequest = ReviewFocusRequest(draft: id) }
    }

    /// Keyboard actions from a comment box or inline file editor.
    private func composerKey(_ action: String, _ id: String, _ text: String) {
        if action == "toggleMode" { setCommentMode(id); return }
        if id.hasPrefix("inline-") { inlineAction(action, id: id, text: text); return }
        guard action == "submit" || action == "cancel" else { return }
        memory.texts[id] = text
        if action == "submit" { post(id, text: text) } else { cancel(id, text: text) }
    }

    private func addDraft(_ draft: ReviewDraft) {
        if let existing = page.drafts.first(where: { $0.target == draft.target && $0.context == draft.context && $0.guideID == draft.guideID && $0.version == draft.version }) {
            focusRequest = ReviewFocusRequest(draft: existing.id)
            // Show where it lives if it isn't on this page.
            if case .lines = existing.target, view == .summary { show(.comments) }
            return
        }
        update { $0.drafts.append(draft) }
        focusRequest = ReviewFocusRequest(draft: draft.id)
    }

    private func post(_ id: String, text: String) {
        guard let draft = page.drafts.first(where: { $0.id == id }), !draft.posting else { return }
        memory.texts[id] = text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            update { page in if let i = page.drafts.firstIndex(where: { $0.id == id }) { page.drafts[i].error = draft.keep || draft.isEdit ? "Write something to save." : "Write something to send." } }
            focusRequest = ReviewFocusRequest(draft: id)
            return
        }
        update { page in if let i = page.drafts.firstIndex(where: { $0.id == id }) { page.drafts[i].posting = true; page.drafts[i].error = nil } }
        // Sent with the draft's own guide and version, whichever guide is showing (R23-2).
        let guideID = draft.guideID, pageID = self.guideID, model = model, memory = memory
        // A line box shows on every page with its lines (#304): unchanged lines go to the step
        // whose page it is sent from, changed lines to their step, wherever the box was opened.
        var stepID = draft.stepID
        if case .lines(let path, let side, let start, let end) = draft.target, draft.context == nil, let p = presentation, p.guide.id == guideID, p.version.number == draft.version {
            let shown: String? = if case .step(let id) = view { id } else { draft.stepID }
            stepID = p.lineCommentStep(shown: shown, path: path, side: side, range: start...end)
        }
        Task {
            do {
                switch draft.target {
                case .lines: _ = try await model.postReviewComment(guideID: guideID, version: draft.version, stepID: stepID, anchor: draft.anchor, context: draft.context, text: text, keep: draft.keep)
                case .text(let step, _, _): _ = try await model.postReviewComment(guideID: guideID, version: draft.version, stepID: step, anchor: draft.anchor, text: text, keep: draft.keep)
                case .step(let step): _ = try await model.postReviewComment(guideID: guideID, version: draft.version, stepID: step, anchor: nil, text: text, keep: draft.keep)
                case .summary: _ = try await model.postReviewComment(guideID: guideID, version: draft.version, stepID: nil, anchor: nil, text: text, keep: draft.keep)
                case .reply(let comment): try await model.replyToReviewComment(guideID: guideID, commentID: comment, text: text)
                case .edit(let comment): try await model.editReviewComment(guideID: guideID, commentID: comment, text: text)
                }
                memory.update(pageID) { $0.drafts.removeAll { $0.id == id } }
                memory.texts[id] = nil
                reportDraft()
            } catch {
                memory.update(pageID) { page in if let i = page.drafts.firstIndex(where: { $0.id == id }) { page.drafts[i].posting = false; page.drafts[i].error = error.localizedDescription } }
            }
        }
    }

    private func cancel(_ id: String, text: String) {
        guard let draft = page.drafts.first(where: { $0.id == id }), !draft.posting else { return }
        update { $0.drafts.removeAll { $0.id == id } }
        memory.texts[id] = nil
        // An edit starts with the comment's text: only changes to it count as discarded.
        let unchanged: String? = if case .edit(let comment) = draft.target { goal.reviewGuides?.first { $0.id == draft.guideID }?.comment(comment)?.textToPost } else { nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != unchanged {
            memory.discarded = (guideID, draft, text)
            notice = "Discarded your " + (draft.isEdit ? "edit." : draft.isReply ? "unsent reply." : "unsent comment."); restorable = true
        }
    }
    /// Deletes a kept comment once the reviewer confirmed (#286).
    private func deleteComment(_ guideID: String, _ commentID: String) {
        deletingComment = nil
        update { page in
            page.drafts.removeAll { $0.guideID == guideID && $0.target == .edit(commentID) }
            page.expansion.expanded.remove(ReviewPage.threadKey(commentID))
        }
        run { try model.deleteReviewComment(guideID: guideID, commentID: commentID) }
    }
    private func restoreDiscarded() {
        notice = nil; restorable = false
        guard let discarded = memory.discarded, discarded.guide == guideID, discarded.draft.guideID == guideID else { return }
        memory.discarded = nil
        memory.texts[discarded.draft.id] = discarded.text
        update { $0.drafts.append(discarded.draft) }
        focusRequest = ReviewFocusRequest(draft: discarded.draft.id)
    }

    /// C in the page: comments on the selected lines.
    private func commentOnSelection(_ value: Any?) {
        guard let p = presentation else { return }
        guard let result = value as? [String: Any] else { notice = "Select lines, or click a line number, to comment on code."; restorable = false; return }
        if let error = result["error"] as? String { notice = error; restorable = false; return }
        if let step = result["t"] as? String, let start = (result["s"] as? NSNumber)?.intValue, let end = (result["e"] as? NSNumber)?.intValue {
            startTextComment(p, step: step, range: start...max(start, end)); return
        }
        guard let path = result["p"] as? String, let rows = result["rows"] as? [[String]] else { return }
        if result["k"] as? String == "u" { notice = "Uncommitted lines can't take comments; ask the lead to commit them first."; restorable = false; return }
        let news = rows.compactMap { $0.count == 2 ? Int($0[1]) : nil }, olds = rows.compactMap { $0.count == 2 ? Int($0[0]) : nil }
        if let first = news.min(), let last = news.max() { startLineComment(p, path: path, side: "new", range: first...last, context: Int(result["x"] as? String ?? "")) }
        else if let first = olds.min(), let last = olds.max() { startLineComment(p, path: path, side: "old", range: first...last) }
    }

    /// `context`: the step's context excerpt the lines were picked in (#205); the box opens there.
    private func startLineComment(_ p: ReviewPresentation, path: String, side: String, range: ClosedRange<Int>, context: Int? = nil) {
        let lines: [String]
        if side == "new" {
            guard let content = p.source.contents[path], range.upperBound <= content.count else { notice = "That code can't be found at the shown head."; restorable = false; return }
            lines = Array(content[(range.lowerBound - 1)..<range.upperBound])
        } else {
            let file = p.source.diff.files.first { ($0.oldPath ?? $0.path) == path || $0.path == path }
            let removed = Dictionary((file?.rows(newLines: nil) ?? []).filter { $0.kind == .removed }.compactMap { row in row.oldLine.map { ($0, row.text) } }, uniquingKeysWith: { a, _ in a })
            lines = range.compactMap { removed[$0] }
            guard lines.count == range.count else { notice = "Comment on removed lines one removed block at a time."; restorable = false; return }
        }
        let anchor = ReviewAnchor(file: path, side: side, start: range.lowerBound, end: range.upperBound, head: p.source.head, lines: lines)
        let shown: String? = if case .step(let id) = view { id } else { nil }
        let excerpt = ReviewPage.excerpt(p, path: path, side: side, range: range)
        var draft = ReviewDraft(guideID: p.guide.id, target: .lines(path: path, side: side, start: range.lowerBound, end: range.upperBound), version: p.version.number,
                                anchor: anchor, title: "Comment on \(path) \(anchor.lineLabel)", excerpt: excerpt)
        // Only an excerpt of the shown step that holds all the lines.
        if let context, side == "new", let shown, let excerpts = p.stepState(shown)?.step.context, excerpts.indices.contains(context), excerpts[context].file == path,
           let lines = p.contextRange(excerpts[context]), lines.contains(range.lowerBound), lines.contains(range.upperBound) { draft.context = context }
        // The step it belongs to (#304): an excerpt's own step, else the step holding the changed
        // lines (a step's page also shows other steps' lines in its files), else the one shown.
        draft.stepID = draft.context != nil ? shown : p.lineCommentStep(shown: shown, path: path, side: side, range: range)
        if shown != nil, let id = draft.stepID, id != shown, let number = p.version.stepNumber(id) { draft.title = "Comment on step \(number): \(path) \(anchor.lineLabel)" }
        addDraft(draft)
    }

    /// A comment on lines of a content step's Markdown source (#417), with their text.
    private func startTextComment(_ p: ReviewPresentation, step id: String, range: ClosedRange<Int>) {
        guard let state = p.stepState(id), state.step.isContent else { return }
        let source = state.step.explanationLines
        guard range.lowerBound >= 1, range.upperBound <= source.count else { notice = "Those lines aren't in the step's text."; restorable = false; return }
        let lines = Array(source[(range.lowerBound - 1)..<range.upperBound])
        let anchor = ReviewAnchor.text(start: range.lowerBound, end: range.upperBound, head: p.version.head, lines: lines)
        addDraft(ReviewDraft(guideID: p.guide.id, target: .text(step: id, start: range.lowerBound, end: range.upperBound), stepID: id, version: p.version.number,
                             anchor: anchor, title: "Comment on step \(state.number): \(state.step.title), \(anchor.lineLabel)", excerpt: lines.joined(separator: "\n")))
    }

    /// Every editor entry point (the IDEA and VS Code links, and o): the real file
    /// must be a regular file inside the checkout's real path (R23-5).
    private func openEditor(folder: String, path: String, line: Int, editor: String) {
        // On a remote host there's no file here to open: copy where it is there instead.
        if workspaceView.isRemote { copyPath(folder: folder, path: path, line: line); return }
        guard let (file, folder) = ExternalEditor.containedFile(path, in: folder) else {
            notice = "ymux doesn't open \(path) in an editor: it isn't a file inside this checkout (it may be a link to somewhere else)."; restorable = false
            return
        }
        Task {
            let result = await Task.detached { Result { try ExternalEditor.open(file: file, line: line, folder: folder, with: editor) } }.value
            if case .failure(let failure) = result { notice = failure.localizedDescription; restorable = false }
        }
    }

    /// A remote checkout's file, as `path:line` on its host, to the pasteboard.
    private func copyPath(folder: String, path: String, line: Int) {
        let text = (folder as NSString).appendingPathComponent(path) + ":\(line)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        notice = "Copied \(text) (on \(source?.remoteHost ?? "the remote host"))."; restorable = false
    }

    /// A remote host's review pictures are fetched when the page first shows them.
    private var fetchMedia: ((String) async -> URL?)? {
        guard workspaceView.isRemote else { return nil }
        let model = model, goalID = goal.id
        return { name in await model.reviewMediaFile(goalID: goalID, name: name) }
    }

    private func run(_ operation: () throws -> Void) { do { try operation() } catch { notice = error.localizedDescription; restorable = false } }
}

/// Markdown for files attached with a comment box's Attach files link (#256).
struct ReviewInsertRequest: Equatable {
    let draft: String
    let text: String
    let id = UUID()
}

/// A comment box to focus once the page shows it; a new value each time.
struct ReviewFocusRequest: Equatable {
    let draft: String
    let token = UUID()
}

/// Lines to highlight and scroll to once the page shows them; a new value each time.
struct ReviewReveal: Equatable {
    let path: String
    let lines: ClosedRange<Int>
    /// A comment thread to show instead of lines (#204).
    var comment: String?
    let token = UUID()
    let at = Date()
    init(path: String, lines: ClosedRange<Int>) { self.path = path; self.lines = lines }
    init(comment: String) { path = ""; lines = 0...0; self.comment = comment }
    /// The top of the page.
    init(top: Bool) { path = ""; lines = 0...0; self.top = top }
    var top = false
    var arguments: [String: Any] { top ? ["t": 1] : comment.map { ["c": $0] } ?? ["p": path, "a": lines.lowerBound, "b": lines.upperBound] }
}

/// The last rendered page, so unrelated workspace updates don't rebuild it.
final class ReviewRenderCache {
    struct Key: Equatable {
        var guide: ReviewGuide, loadedAt: Date?, version: Int, view: ReviewView, expansion: ReviewExpansion, drafts: [ReviewDraft], theme: WorkspaceTheme, fontSize: Double
        var authors: [String: String]
        var sideBySide: Bool
        var inlineEdit: ReviewPage.InlineEdit?
        var editedPaths: Set<String>
        var keys: ReviewPage.Keys
    }
    private var key: Key?
    private var html = ""
    func html(for key: Key, render: () -> String) -> String {
        if key != self.key { html = render(); self.key = key }
        return html
    }
}

/// What the page held before a re-render or as the reviewer scrolled and typed.
struct ReviewSnapshot {
    var identity: String
    var scroll: Double
    var texts: [String: String]
    init(identity: String, _ value: Any?) {
        let object = value as? [String: Any] ?? [:]
        self.identity = identity
        scroll = (object["y"] as? NSNumber)?.doubleValue ?? 0
        texts = object["d"] as? [String: String] ?? [:]
    }
}

/// The Review page's web view (#188). It has no input context except while a
/// comment box has focus (#65), so the page's keys work with any input method,
/// and an input method works in the box. Keys the page doesn't type go to
/// the review's shortcuts.
final class ReviewWKWebView: WKWebView {
    var inlineDraft: String?
    var onSelection: ((Any?) -> Void)?
    var onKey: ((ShortcutAction?) -> Void)?
    var onComposer: ((String, String, String) -> Void)?
    var onOpen: ((String, Int) -> Void)?
    var onSnapshot: ((ReviewSnapshot) -> Void)?
    var onLink: ((URL) -> Void)?
    /// Stores pasted files for the comment box with this draft ID and returns
    /// their Markdown, or nil for an ordinary paste (#256).
    var onAttachmentPaste: ((EditorPaste, String) throws -> String?)?
    var identity = ""
    /// Reads the place a page still loading will get back, not its top (#259).
    weak var reload: ReviewPageReload?
    private var allowInputContext = false
    private var pendingSnapshot: DispatchWorkItem?

    /// When the page appears with nothing focused (the Review segment or a link
    /// was clicked, and the previous tab's view went away with the focus), it
    /// takes focus, so its keys work without clicking into it first (#198).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, !self.isHiddenOrHasHiddenAncestor,
                  window.firstResponder == nil || window.firstResponder === window else { return }
            window.makeFirstResponder(self)
        }
    }

    // MARK: Input context

    /// AppKit and WebKit ask this for the context to send keys through. WebKit
    /// answers nil unless a text field has focus, and otherwise asks
    /// `_web_superInputContext`, which may then return the real one.
    override var inputContext: NSTextInputContext? {
        let outer = allowInputContext
        allowInputContext = true
        defer { allowInputContext = outer }
        return super.inputContext
    }
    /// WebKit also calls this directly: to discard marked text when the view
    /// resigns first responder, and to find the input method for each key typed.
    /// Without a comment box focused it gets nil: the discard call started an
    /// input-method session that stalled Sogou for 3 seconds (#65). With one
    /// focused it gets the real context, so each key goes through the input
    /// method as in Safari. With nil there, a key that only composed text
    /// (pinyin, or a dead key such as ⌥E) did nothing in the page and came back
    /// as unhandled, which ends in the alert sound (#188). Private WebKit API, as
    /// in the discussion's web view.
    @objc func _web_superInputContext() -> NSTextInputContext? {
        guard allowInputContext || editingText else { return nil }
        // NSView's own context, which WebKit's implementation of this method returns.
        let selector = #selector(getter: NSView.inputContext)
        guard let method = class_getInstanceMethod(NSView.self, selector) else { return nil }
        typealias Getter = @convention(c) (NSView, Selector) -> Unmanaged<NSTextInputContext>?
        return unsafeBitCast(method_getImplementation(method), to: Getter.self)(self, selector)?.takeUnretainedValue()
    }
    /// A comment box has focus.
    var editingText: Bool { inputContext != nil }
    private var composing: Bool {
        let selector = NSSelectorFromString("hasMarkedText")
        guard responds(to: selector), let method = class_getInstanceMethod(type(of: self), selector) else { return false }
        typealias Check = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method_getImplementation(method), to: Check.self)(self, selector)
    }

    // MARK: Keys

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if window?.firstResponder === self, handleCommentModeKey(event) { return true }
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "s",
           inlineDraft != nil, window?.firstResponder === self, editingText, !composing {
            composerKey("save"); return true
        }
        if window?.firstResponder === self, !editingText, !modifiers.isDisjoint(with: [.command, .control]), let action = Shortcuts.review(event) {
            perform(action); return true
        }
        if Shortcuts.matches(event, .send), window?.firstResponder === self, editingText, !composing {
            composerKey("submit"); return true
        }
        // WebKit can paste directly in the page without going through Paste.
        if modifiers == .command || modifiers == [.command, .option, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "v", window?.firstResponder === self,
           editingText, !composing, pasteFrom(.general, asText: modifiers != .command) { return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if handleCommentModeKey(event) { return }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        if event.keyCode == 53, modifiers.isEmpty, !composing {
            if !event.isARepeat { escapeDraft() }
            return
        }
        if editingText {
            if !composing, Shortcuts.matches(event, .send) { composerKey("submit"); return }
            // Tab types a tab (#306). WebKit would move focus to the next box, or
            // out of the page to the goal's discussion composer. Shift-Tab still
            // leaves the box, as in the discussion composer (#132).
            if !composing, event.keyCode == 48, modifiers.isEmpty, !event.modifierFlags.contains(.shift) {
                insertDraftText("\t", draft: ""); return
            }
            super.keyDown(with: event); scheduleSnapshot(); return
        }
        guard let action = Shortcuts.review(event) else {
            super.keyDown(with: event)
            if modifiers.isEmpty { scheduleSnapshot() }
            return
        }
        perform(action)
    }
    private func perform(_ action: ShortcutAction) {
        switch action {
        case .reviewComment:
            evaluateJavaScript(ReviewPage.selectionScript) { [weak self] value, _ in self?.onSelection?(value) }
        case .reviewNextBlock, .reviewPreviousBlock:
            evaluateJavaScript(ReviewPage.navScript(action == .reviewNextBlock ? 1 : -1)) { [weak self] value, _ in
                if (value as? [String: Any])?["end"] != nil { NSSound.beep() }
                self?.scheduleSnapshot()
            }
        case .reviewOpen:
            evaluateJavaScript(ReviewPage.openScript) { [weak self] value, _ in
                guard let found = value as? [String: Any], let path = found["p"] as? String, !path.isEmpty else { NSSound.beep(); return }
                self?.onOpen?(path, Int(found["at"] as? String ?? "") ?? 1)
            }
        case .reviewExpand:
            evaluateJavaScript(ReviewPage.expandScript) { [weak self] value, _ in
                guard let href = value as? String, let url = URL(string: href) else { NSSound.beep(); return }
                self?.onLink?(url)
            }
        default: onKey?(action)
        }
    }
    private func handleCommentModeKey(_ event: NSEvent) -> Bool {
        guard Shortcuts.matches(event, .reviewCommentMode), !composing else { return false }
        if !event.isARepeat {
            evaluateJavaScript(ReviewPage.commentModeDraftScript) { [weak self] value, _ in
                if let id = value as? String { self?.onComposer?("toggleMode", id, "") }
            }
        }
        return true
    }

    private func escapeDraft() {
        evaluateJavaScript(ReviewPage.escapeDraftScript) { [weak self] value, _ in
            guard let found = value as? [String: Any] else { self?.onKey?(nil); return }
            if let id = found["d"] as? String { self?.onComposer?("cancel", id, found["t"] as? String ?? "") }
        }
    }
    private func composerKey(_ action: String) {
        evaluateJavaScript(ReviewPage.focusedDraftScript) { [weak self] value, _ in
            guard let found = value as? [String: Any], let id = found["d"] as? String else { return }
            self?.onComposer?(action, id, found["t"] as? String ?? "")
        }
    }

    // MARK: Pasting files (#256)

    /// WebKit implements paste: privately. Leave inline source edits and
    /// unsupported pasteboard types to WebKit's original implementation.
    @objc func paste(_ sender: Any?) {
        if !editingText || !pasteFrom(.general, sender: sender) { webKitPaste(sender) }
    }
    @objc func pasteAsPlainText(_ sender: Any?) {
        if editingText { _ = pasteFrom(.general, asText: true, sender: sender) }
    }
    func pasteFrom(_ board: NSPasteboard, asText: Bool = false, sender: Any? = nil) -> Bool {
        guard let attach = onAttachmentPaste, Self.hasAttachments(board) || board.availableType(from: [.string]) != nil else { return false }
        let change = board.changeCount, page = identity
        let script = """
        (()=>{const box=\(ReviewPage.focusedDraftScript), a=document.activeElement;
        return box&&!a.readOnly?{...box,start:a.selectionStart,end:a.selectionEnd}:null})()
        """
        evaluateJavaScript(script) { [weak self] value, _ in
            guard let self, page == self.identity, change == board.changeCount,
                  let found = value as? [String: Any], let id = found["d"] as? String, let draft = found["t"] as? String,
                  let start = found["start"] as? Int, let end = found["end"] as? Int,
                  start >= 0, end >= start, end <= draft.utf16.count else { return }
            if id == self.inlineDraft { self.webKitPaste(sender); return }
            let paste = EditorPaste(board, draft: draft, selection: NSRange(location: start, length: end - start), asText: asText)
            do {
                let link = try attach(paste, id)
                if let text = link.map({ $0 + "\n" }) ?? paste.markdown ?? board.string(forType: .string) {
                    self.insertDraftText(text, draft: id, paste: paste)
                }
            } catch { /* The draft shows the import error. */ }
        }
        return true
    }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if let bridge = navigationDelegate as? ReviewWebView.Bridge {
            bridge.fileMenu.update(menu, remote: bridge.mentionHost?.view.isRemote == true, assets: bridge.assets, worktree: bridge.worktree, media: bridge.media)
        }
        // WebKit otherwise sends the context menu's Paste straight to the web process.
        guard editingText, let item = menu.item(withTag: WebMenuItemTagPaste) else { return }
        item.target = self
        item.action = #selector(paste(_:))
    }
    static func hasAttachments(_ board: NSPasteboard) -> Bool { board.availableType(from: [.fileURL, .png, .tiff]) != nil }
    private func webKitPaste(_ sender: Any?) {
        let selector = #selector(paste(_:))
        guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return }
        typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        unsafeBitCast(method_getImplementation(method), to: Action.self)(self, selector, sender as AnyObject?)
    }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(pasteAsPlainText(_:)) { return editingText }
        if super.validateUserInterfaceItem(item) { return true }
        // WebKit may not offer Paste for a file or an image in a plain text box. Asked only
        // then: menus are validated on every keystroke, and this asks the pasteboard (#432).
        return item.action == #selector(paste(_:)) && editingText && onAttachmentPaste != nil && Self.hasAttachments(.general)
    }
    /// Puts Markdown into a comment box at its selection, as typing would.
    func insertDraftText(_ text: String, draft: String, paste: EditorPaste? = nil) {
        var arguments: [String: Any] = ["d": draft, "s": text]
        var script = ReviewPage.insertDraftTextBody
        if let paste {
            // A key or click between the two calls can invalidate the length
            // check. Never replace a different selection or refocus a stale box.
            arguments["original"] = paste.draft
            arguments["start"] = paste.selection.location
            arguments["end"] = NSMaxRange(paste.selection)
            script = """
            const box = document.activeElement;
            if(box.id !== 'draft-'+d || box.value !== original || box.selectionStart !== start || box.selectionEnd !== end) return null;
            """ + script
        }
        callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { [weak self] result in
            if case .success(let value) = result, value is String { self?.scheduleSnapshot() } else { NSSound.beep() }
        }
    }

    // MARK: Remembering scroll and drafts

    override func scrollWheel(with event: NSEvent) { super.scrollWheel(with: event); scheduleSnapshot() }
    override func mouseUp(with event: NSEvent) { super.mouseUp(with: event); scheduleSnapshot() }
    /// Reads the scroll position and the comment boxes' text a moment after the
    /// reviewer stops, so they survive leaving the tab or the goal.
    func scheduleSnapshot() {
        pendingSnapshot?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.snapshot(nil) }
        pendingSnapshot = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    func snapshot(_ then: ((ReviewSnapshot) -> Void)?) {
        let identity = identity
        let deliver: (Any?) -> Void = { [weak self] value in
            let snapshot = ReviewSnapshot(identity: identity, value)
            if !identity.isEmpty, value != nil { self?.onSnapshot?(snapshot) }
            then?(snapshot)
        }
        if let reload { reload.read(self, deliver) } else { evaluateJavaScript(ReviewPage.snapshotScript) { value, _ in deliver(value) } }
    }
}

struct ReviewWebView: NSViewRepresentable {
    let html: String
    /// Changes when another page is shown; the same page keeps its scroll position.
    let identity: String
    /// Where a newly shown page starts: where the reviewer left it.
    let initialScroll: Double
    let focus: ReviewFocusRequest?
    var reveal: ReviewReveal?
    /// The page search, kept across re-renders.
    var find: LedgerFind?
    /// The host whose review this is, to say where another host's goal is (#478).
    var mentionHost: (any WorkspaceHost)?
    var worktree: String?
    /// The goal's stored review pictures, served to the page as `ymux-media:`.
    var media: URL?
    /// For a remote host: fetches a picture that isn't in `media` yet into it.
    var fetchMedia: ((String) async -> URL?)?
    /// The goal's discussion folder: pasted pictures served as `ymux-asset:` (#256).
    var assets: URL?
    /// Markdown for attached files to put into a comment box.
    var insert: ReviewInsertRequest?
    var onAttachmentPaste: ((EditorPaste, String) throws -> String?)?
    /// Match count and current index (-1 when none) after each search.
    var onFind: ((Int, Int) -> Void)?
    /// Whether a reveal found its lines.
    var onReveal: ((Bool, ReviewReveal) -> Void)?
    var inlineDraft: String?
    let onLink: (URL) -> Void
    let onSelection: (Any?) -> Void
    let onKey: (ShortcutAction?) -> Void
    let onComposer: (String, String, String) -> Void
    let onOpen: (String, Int) -> Void
    let onSnapshot: (ReviewSnapshot) -> Void
    func makeCoordinator() -> Bridge { Bridge() }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: ReviewMedia.scheme)
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: "ymux-asset")
        context.coordinator.fileMenu.install(in: configuration.userContentController)
        ReviewPagePatch.install(in: configuration.userContentController)
        let view = ReviewWKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.reload = context.coordinator.reload
        view.setValue(false, forKey: "drawsBackground")
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        let bridge = context.coordinator
        bridge.worktree = worktree
        bridge.mentionHost = mentionHost; bridge.onLink = onLink; bridge.onComposer = onComposer; bridge.onFind = onFind; bridge.media = media; bridge.fetchMedia = fetchMedia; bridge.assets = assets; bridge.onReveal = onReveal
        bridge.setFind(find)
        if let view = view as? ReviewWKWebView {
            view.onSelection = onSelection; view.onKey = onKey; view.onComposer = onComposer; view.onOpen = onOpen; view.onSnapshot = onSnapshot; view.onLink = onLink
            view.onAttachmentPaste = onAttachmentPaste
            view.inlineDraft = inlineDraft
        }
        if let insert, insert != bridge.insert { bridge.insert = insert; bridge.pendingInsert = insert }
        if let focus, focus != bridge.focus { bridge.focus = focus; bridge.pendingFocus = focus.draft }
        bridge.reveal = reveal
        bridge.show(html, identity: identity, initialScroll: initialScroll, in: view)
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Bridge) {
        (view as? ReviewWKWebView)?.snapshot(nil)
    }
    final class Bridge: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        let fileMenu = WebFileMenu()
        var worktree: String?
        private var html = "", identity = ""
        private var initialScroll: Double = 0
        private var shownHTML: String?, shownIdentity: String?
        private var readingForNavigation = false
        private var patch: UUID?
        /// The page's goal links and bare goal IDs (#478). `html` and `shownHTML` keep their placeholders.
        private let mentions = GoalMentionPage()
        var mentionHost: (any WorkspaceHost)?
        override init() {
            super.init()
            mentions.busy = { [weak self] in self.map { !$0.reload.loaded || $0.patch != nil } ?? true }
        }
        var media: URL?, assets: URL?
        var fetchMedia: ((String) async -> URL?)?
        /// Tasks the page stopped while their picture was being fetched.
        private var stopped: Set<ObjectIdentifier> = []
        /// A stored picture or video (round 4): only a content-named file directly
        /// in the goal's media folder, in byte ranges for video. Or a picture
        /// pasted into a comment (#256), from the discussion's assets as there.
        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            if KaTeX.answer(task) { return }
            do {
                if task.request.url?.scheme == "ymux-asset" {
                    guard let assets, let url = task.request.url, let file = LedgerMarkdown.assetImageFile(url, directory: assets) else { throw YmuxError.message("Unavailable") }
                    let data = try Data(contentsOf: file)
                    task.didReceive(URLResponse(url: url, mimeType: "image/png", expectedContentLength: data.count, textEncodingName: nil))
                    task.didReceive(data); task.didFinish(); return
                }
                guard let folder = media, let url = task.request.url, url.host == "media", url.pathComponents.count == 2, ReviewMedia.isName(url.lastPathComponent) else { throw YmuxError.message("Unavailable") }
                let root = folder.resolvingSymlinksInPath().standardizedFileURL, file = root.appendingPathComponent(url.lastPathComponent)
                if let fetchMedia, !FileManager.default.fileExists(atPath: file.path) {
                    // A remote host's picture: fetched into the folder, then served from it as here.
                    let name = url.lastPathComponent, id = ObjectIdentifier(task)
                    Task { @MainActor in
                        let fetched = await fetchMedia(name)
                        guard self.stopped.remove(id) == nil else { return }
                        if fetched == nil { task.didFailWithError(YmuxError.message("Unavailable")) } else { self.webView(webView, start: task) }
                    }
                    return
                }
                guard file.resolvingSymlinksInPath().standardizedFileURL.path == file.path, (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { throw YmuxError.message("Unavailable") }
                let data = try Data(contentsOf: file, options: .mappedIfSafe)
                guard data.count <= ReviewMedia.videoLimit else { throw YmuxError.message("Unavailable") }
                // The bytes asked for (start-end, start- or the last n), else the whole file (R4-11).
                let partial = ReviewMedia.byteRange(task.request.value(forHTTPHeaderField: "Range"), count: data.count)
                let range = partial ?? 0..<data.count, status = partial == nil ? 200 : 206
                var headers = ["Content-Type": ReviewMedia.mimeType(url.lastPathComponent), "Content-Length": String(range.count), "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
                if status == 206 { headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(data.count)" }
                guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else { throw YmuxError.message("Unavailable") }
                task.didReceive(response); task.didReceive(data.subdata(in: range)); task.didFinish()
            } catch { task.didFailWithError(error) }
        }
        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { if fetchMedia != nil { stopped.insert(ObjectIdentifier(task)) } }
        let reload = ReviewPageReload()
        var focus: ReviewFocusRequest?
        var pendingFocus: String?
        /// A line to keep in place on the render caused by opening a gap.
        var pendingGapAnchor: [String: Any]?
        var insert: ReviewInsertRequest?, pendingInsert: ReviewInsertRequest?
        var onLink: ((URL) -> Void)?
        var onComposer: ((String, String, String) -> Void)?
        private var find: LedgerFind?, findIndex = -1, findStep = 0, revealFind = false
        var reveal: ReviewReveal?
        private var triedReveal: ReviewReveal?, completedReveal: ReviewReveal?
        var onReveal: ((Bool, ReviewReveal) -> Void)?
        var onFind: ((Int, Int) -> Void)?

        func setFind(_ next: LedgerFind?) {
            guard next != find else { return }
            if next?.query == find?.query { findStep += next?.step ?? 0 }
            else { findIndex = -1; findStep = 0 }
            find = next
            revealFind = true
        }

        func show(_ html: String, identity: String, initialScroll: Double, in view: WKWebView) {
            self.html = html
            self.identity = identity
            self.initialScroll = initialScroll
            render(view)
        }

        private func render(_ view: WKWebView) {
            guard !readingForNavigation else { return }
            if shownIdentity != identity || shownHTML == nil {
                // A navigation may supersede a patch waiting for an IME to finish.
                patch = nil
                guard shownIdentity != nil, let review = view as? ReviewWKWebView else { navigate(view, from: nil); return }
                readingForNavigation = true
                review.snapshot { [weak self, weak view] snapshot in
                    guard let self, let view else { return }
                    self.readingForNavigation = false
                    if self.shownIdentity != self.identity || self.shownHTML == nil { self.navigate(view, from: snapshot) }
                    else { self.render(view) }
                }
                return
            }
            guard reload.loaded, patch == nil else { return }
            guard shownHTML != html else { runPageRequests(view); return }

            let next = html, page = identity, token = UUID()
            let focus = pendingFocus, gap = pendingGapAnchor
            let reveal = revealToShow(retry: true)
            let query = find?.query, step = findStep, showsMatch = revealFind
            let search = query.map { LedgerFindScript.source($0, index: findIndex, step: step, reveal: showsMatch) }
            var options: [String: Any] = [:]
            options["focus"] = focus; options["gapAnchor"] = gap; options["reveal"] = reveal?.arguments
            options["revealFind"] = showsMatch
            pendingFocus = nil; pendingGapAnchor = nil
            findStep = 0; revealFind = false
            patch = token

            mentions.show(next, on: mentionHost, in: view)
            ReviewPagePatch.apply(mentions.fill(next), options: options, find: search, to: view) { [weak self, weak view] result in
                guard let self, let view, self.patch == token, self.identity == page else { return }
                self.patch = nil
                switch result {
                case .success(let value):
                    let state = value as? [String: Any]
                    if state?["retry"] as? Bool == true {
                        self.pendingFocus = self.pendingFocus ?? focus
                        self.pendingGapAnchor = self.pendingGapAnchor ?? gap
                        if self.find?.query == query { self.findStep += step; self.revealFind = self.revealFind || showsMatch }
                    } else {
                        self.shownHTML = next
                        self.mentions.settled()
                        if let reveal { self.reportReveal(state?["revealed"], reveal) }
                        self.reportFind(state?["matches"], query: query)
                        (view as? ReviewWKWebView)?.scheduleSnapshot()
                    }
                case .failure:
                    // Recover if WebKit lost the document while it was being patched.
                    self.pendingFocus = self.pendingFocus ?? focus
                    self.revealFind = self.revealFind || showsMatch
                    if self.find?.query == query { self.findStep += step }
                    self.shownHTML = nil
                }
                self.render(view)
            }
        }

        private func navigate(_ view: WKWebView, from snapshot: ReviewSnapshot?) {
            let samePage = shownIdentity == identity
            var restore: [String: Any] = ["y": samePage ? snapshot?.scroll ?? initialScroll : initialScroll,
                                         "d": snapshot?.texts ?? [:]]
            restore["focus"] = pendingFocus
            pendingFocus = nil; pendingGapAnchor = nil
            triedReveal = nil; completedReveal = nil
            (view as? ReviewWKWebView)?.identity = identity
            shownIdentity = identity; shownHTML = html
            mentions.show(html, on: mentionHost, in: view)
            reload.load(view, html: mentions.fill(html), restore: restore)
        }

        private func revealToShow(retry: Bool) -> ReviewReveal? {
            guard let reveal, reveal != completedReveal, retry || reveal != triedReveal,
                  Date().timeIntervalSince(reveal.at) < 5 else { return nil }
            return reveal
        }

        private func reportReveal(_ value: Any?, _ request: ReviewReveal) {
            guard request == reveal else { return }
            triedReveal = request
            let found = value as? Bool ?? false
            if found { completedReveal = request }
            onReveal?(found, request)
        }

        private func reportFind(_ value: Any?, query: String?) {
            guard let query, (find?.query ?? "") == query, let result = value as? [NSNumber], result.count == 2 else { return }
            findIndex = result[1].intValue
            onFind?(result[0].intValue, findIndex)
        }

        private func runPageRequests(_ view: WKWebView, afterNavigation: Bool = false) {
            let page = identity
            if let id = pendingFocus { pendingFocus = nil; ReviewPageReload.apply(["focus": id], to: view) }
            if let request = pendingInsert, let review = view as? ReviewWKWebView {
                pendingInsert = nil
                review.insertDraftText(request.text, draft: request.draft)
            }
            if let request = revealToShow(retry: false) {
                triedReveal = request
                view.callAsyncJavaScript(ReviewPage.revealBody, arguments: ["s": request.arguments], in: nil, in: .page) { [weak self] result in
                    guard self?.identity == page, case .success(let value) = result else { return }
                    self?.reportReveal(value, request)
                }
            }
            if revealFind || (afterNavigation && find != nil) {
                let query = find?.query ?? ""
                let script = LedgerFindScript.source(query, index: findIndex, step: findStep, reveal: revealFind)
                revealFind = false; findStep = 0
                view.evaluateJavaScript(script) { [weak self] value, _ in
                    if self?.identity == page { self?.reportFind(value, query: query) }
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard reload.finished(navigation, in: webView) else { return }
            mentions.settled()
            if shownHTML == html, shownIdentity == identity { runPageRequests(webView, afterNavigation: true) }
            else { render(webView) }
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
            // In-page anchors (the All files list) and the loaded page itself.
            if url.scheme == "about" { decisionHandler(.allow); return }
            decisionHandler(.cancel)
            guard navigationAction.navigationType == .linkActivated else { return }
            guard let (operation, values) = ReviewPage.action(url) else { onLink?(url); return }
            if operation == "gap", values["on"] != "0" {
                let page = identity, source = html
                webView.callAsyncJavaScript(ReviewPage.gapAnchorBody, arguments: ["href": url.absoluteString], in: nil, in: .page) { [weak self] result in
                    guard let self, self.identity == page else { return }
                    if self.html == source, case .success(let value) = result { self.pendingGapAnchor = value as? [String: Any] }
                    self.onLink?(url)
                }
                return
            }
            // Read a comment or file edit directly from its box before acting.
            if let id = values["d"],
               ["post", "cancel", "savehunk", "cancelhunk", "reloadhunk", "wholehunk"].contains(operation) {
                webView.evaluateJavaScript(ReviewPage.draftTextScript(id)) { [weak self] value, _ in
                    if let text = value as? String { self?.onComposer?(operation == "post" ? "submit" : operation, id, text) }
                    else if operation == "post" || operation == "cancel" { self?.onLink?(url) }
                }
                return
            }
            onLink?(url)
        }
    }
}
