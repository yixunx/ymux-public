import SwiftUI
import WebKit
import UniformTypeIdentifiers
import YmuxCore
import YmuxCanvas
import YmuxMac
import YmuxProtocol

struct GoalCommentEditor: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let goalID: String
    let entry: GoalLedgerEntry
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var preview = false
    @State private var error: String?
    @State private var importing = false
    @State private var attachmentEditor = AttachmentTextEditor.Handle()
    @Environment(\.workspaceTheme) private var theme
    @State private var focused = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit comment").font(.title2.weight(.semibold))
            Text("Original author: " + entry.author).font(.caption).foregroundStyle(.secondary)
            Picker("Comment editor", selection: $preview) { Text("Write").tag(false); Text("Preview").tag(true) }.pickerStyle(.segmented).labelsHidden().frame(width: 160)
            if preview {
                LedgerWebView(html: LedgerMarkdown.document(LedgerMarkdown.render(text), theme: workspaceView.state.settings.workspaceTheme, fontSize: workspaceView.state.settings.discussionTextSize), assetDirectory: model.goalLedgerURL(goalID)?.deletingLastPathComponent(), identity: "edit-" + entry.id, entryCount: 0, onLink: { LocalLinks.openGoalLink($0, model: model, goalID: goalID) }, mentionHost: model, onAction: { _, _, _ in }).frame(minHeight: 220)
            } else {
                // Takes pasted, dropped and attached files as the reply box does (#325).
                AttachmentTextEditor(text: $text, focused: $focused, fontSize: workspaceView.state.settings.discussionTextSize, label: "Edit comment Markdown", handle: attachmentEditor, attachmentPaste: { paste in
                    do { let result = try model.importGoalLedgerPasteboard(goalID, pasteboard: paste.board, reply: paste.reply); error = nil; return result }
                    catch { self.error = error.localizedDescription; throw error }
                })
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.borderColor))
            }
            Text("Updates saved discussion history. Send a new reply to change the agent's instructions.").font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(theme.dangerColor).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("\(text.count) / 32,000").font(.caption).foregroundStyle(text.count > 32000 ? theme.dangerColor : .secondary)
                Button { importing = true } label: { Image(systemName: "paperclip") }.buttonStyle(.borderless).help("Attach files").disabled(preview)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save changes") {
                    do { try model.editGoalLedgerComment(goalID, entryID: entry.id, text: text, expectedRevision: entry.revision ?? 0); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 32000)
            }
        }.padding(20).frame(width: 600, height: 430)
        .onAppear { text = entry.body; focused = true }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true, onCompletion: attach)
    }
    /// The paperclip's files, into the goal's discussion folder.
    private func attach(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard urls.count <= 20 else { throw YmuxError.message("Attach up to 20 files at a time") }
            let markdown = try urls.map { try model.importGoalLedgerFile(goalID, url: $0) }.joined(separator: "\n\n")
            if !attachmentEditor.insertAttachment(markdown) {
                text += (text.isEmpty ? "" : "\n\n") + markdown + "\n"
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

/// Ledger HTML is never editable, but WebKit still sends -discardMarkedText to
/// its base input context when it resigns first responder. That activates an
/// input-method session for the web view; Sogou then queries its selection
/// while AppKit synchronously activates the reply editor, so both wait for the
/// 3-second input-method timeout (#65). Without that context the transition
/// matches a native read-only view. `_web_superInputContext` is private WebKit
/// API: if it is renamed, this override becomes inert and the old behavior returns.
///
/// ← and → (no modifiers) move to the previous or next message, stopping at
/// "Show earlier messages", where Return loads them. ↑/↓ and the other keys
/// keep WebKit's behavior.
final class ReadOnlyWebView: WKWebView {
    @objc func _web_superInputContext() -> NSTextInputContext? { nil }
    /// A discussion's spare view (#270): it never takes focus, clicks or VoiceOver, also while
    /// it's being prepared (unhidden at alpha 0, above the shown one).
    var isSpare = false
    override var acceptsFirstResponder: Bool { !isSpare && super.acceptsFirstResponder }
    override func becomeFirstResponder() -> Bool { !isSpare && super.becomeFirstResponder() }
    override func hitTest(_ point: NSPoint) -> NSView? { isSpare ? nil : super.hitTest(point) }
    // A click from the reply editor should reach the discussion even if a
    // different window is key. Keep WebKit's focus and mouse handling.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard !isSpare else { return false }
        if event?.type == .leftMouseDown, window?.firstResponder is AttachmentTextView { return true }
        return super.acceptsFirstMouse(for: event)
    }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard !isSpare, let bridge = navigationDelegate as? LedgerWebView.Bridge else { return }
        bridge.fileMenu.update(menu, remote: bridge.mentionHost?.view.isRemote == true, assets: bridge.assets)
    }
    override func mouseUp(with event: NSEvent) {
        clearHighlight()
        super.mouseUp(with: event)
        guard !isSpare, let window = window as? MouseGestureWindow, window.holdsMouseGestureLayout else { return }
        let point = convert(event.locationInWindow, from: nil)
        let y = isFlipped ? point.y : bounds.height - point.y
        evaluateJavaScript(DiscussionPatch.blankClickScript(x: point.x, y: y)) { [weak window] value, _ in
            if value as? Bool == true { window?.finishBlankClick(event) }
        }
    }
    override func isAccessibilityHidden() -> Bool { isSpare || super.isAccessibilityHidden() }
    func clearHighlight() {
        guard !isSpare else { return }
        highlighted = nil
        evaluateJavaScript(DiscussionPatch.clearHighlightScript(), completionHandler: nil)
    }
    /// The element ←/→ last highlighted, so Return is taken only on the gap.
    var highlighted: String?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // WebKit claims ⌘W even in a read-only page. Let the menu bar decide
        // whether to close the current manager conversation or the window.
        if Shortcuts.matches(event, .closeManagerConversation) || Shortcuts.matches(event, .closeWindow) { return false }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers.isEmpty else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 53:
            clearHighlight()
            super.keyDown(with: event)
        case 123, 124:
            evaluateJavaScript(DiscussionPatch.stepScript(event.keyCode == 124 ? 1 : -1)) { [weak self] value, _ in self?.highlighted = value as? String }
        case 36 where highlighted == "gap", 76 where highlighted == "gap":
            guard let bridge = navigationDelegate as? LedgerWebView.Bridge else { return }
            bridge.expand(self, keyboard: true)
        default: super.keyDown(with: event)
        }
    }
}

struct LedgerScrollTarget: Equatable {
    let entryID: String
    private let request = UUID()
    var action: String? = nil
}

/// A discussion search. The page holds only part of a long discussion, so the
/// page searches the saved entries and names the message to show; the page marks the
/// query inside it (#237). `request` increments for each step and each new message.
struct LedgerFind: Equatable {
    var query = ""
    var step = 0
    var request = 0
    var entryID: String?
    /// Which match of the message to start on: its first, or its last when stepping back.
    var arrivesAtEnd = false
}

struct LedgerWebView: NSViewRepresentable {
    let html: String
    /// When set, `html` is these blocks inside `<main id="thread">`, and changes
    /// that keep the head are applied as a patch instead of a reload (#121).
    var patchable: (head: NextThreadHTML.Head, blocks: [DiscussionPatch.Block])? = nil
    let assetDirectory: URL?
    let identity: String
    let entryCount: Int
    var opensAtBottom = false
    var revealNewEntry = false
    var opensTallIncomingAtStart = false
    var scrollTarget: LedgerScrollTarget?
    var highlightScrollTarget = true
    var find: LedgerFind?
    /// A step ran past the current message's matches, in this direction.
    var onFindEdge: ((Int) -> Void)?
    /// A remote goal's images and file links: fetches `assets/…` into `assetDirectory` when it isn't there.
    var fetchAsset: (@MainActor (String) async -> Bool)? = nil
    var onAttachmentError: ((String) -> Void)? = nil
    var onLink: ((URL) -> Void)? = nil
    /// The window's goal discussion registers here, so a goal switch can show the next
    /// goal's page in it before the rest of the window changes (#270).
    var handle: DiscussionHandle? = nil
    /// The host whose page this is, to say where another host's goal is (#478); nil for this Mac.
    var mentionHost: (any WorkspaceHost)? = nil
    @Environment(\.agentPanelSelection) private var panelSelection
    /// Only saved apps on this page may open in the inspector.
    var apps: InlineAppPage? = nil
    var onChoice: ((String, Int, [String]) -> Void)? = nil
    let onAction: (String, String, String) -> Void
    func makeCoordinator() -> Bridge { Bridge() }
    func makeNSView(context: Context) -> LedgerStack {
        PerfMarks.mark("web.make.begin"); defer { PerfMarks.mark("web.make.end") }
        // A goal page switches goals in its spare (#270); every discussion uses one for themes (#496).
        return LedgerStack(bridge: context.coordinator, spare: patchable != nil)
    }
    static func dismantleNSView(_ stack: LedgerStack, coordinator: Bridge) {
        stack.updateApps(nil, identity: "", panel: nil)
    }
    func updateNSView(_ stack: LedgerStack, context: Context) {
        if let handle { handle.stack = stack }
        stack.updateApps(apps, identity: identity, panel: panelSelection)
        // A theme change whose page is ready in the spare view (#496), shown in the update that
        // changes the rest of the window.
        if let patchable { ThemeChange.flip(stack, identity: identity, head: patchable.head, blocks: patchable.blocks) }
        // A goal switch whose page is ready in the spare view (#270): show it in this update,
        // the one that changes the rest of the window, so they change in the same frame.
        if let patchable, let spare = stack.spareBridge, spare.ready, spare.identity == identity, spare.head == patchable.head, spare.blocks == patchable.blocks {
            stack.flip(); PerfMarks.mark("web.flipped")
        }
        let view = stack.current, bridge = stack.currentBridge
        bridge.onChoice = onChoice; bridge.mentionHost = mentionHost
        bridge.assets = assetDirectory; bridge.onAction = onAction; bridge.onFindEdge = onFindEdge; bridge.fetchAsset = fetchAsset; bridge.onAttachmentError = onAttachmentError; bridge.onLink = onLink
        let target = scrollTarget != bridge.target ? scrollTarget : nil
        let clearReveal = bridge.targetHighlighted && !highlightScrollTarget
        bridge.target = scrollTarget
        bridge.targetHighlighted = highlightScrollTarget
        if clearReveal {
            view.evaluateJavaScript(DiscussionPatch.clearHighlightScript(onlyReveal: true), completionHandler: nil)
        }
        let findChanged = find != bridge.find
        let step = findChanged && find?.query == bridge.find?.query && find?.entryID == bridge.find?.entryID ? find?.step ?? 0 : 0
        if findChanged, step == 0 { bridge.findIndex = find?.arrivesAtEnd == true ? LedgerFindScript.lastMatch : LedgerFindScript.firstMatch }
        bridge.find = find
        if let patchable, bridge.identity == identity, bridge.head?.colors != patchable.head.colors {
            bridge.updateColors(patchable.head, html: html, in: view)
            if let spare = stack.spare { stack.spareBridge?.updateColors(patchable.head, in: spare) }
        }
        let unchanged = patchable.map { bridge.head == $0.head && bridge.blocks == $0.blocks } ?? (bridge.html == html)
        guard !unchanged || bridge.identity != identity else {
            if let target {
                if bridge.loading { bridge.anchor = target.entryID }
                else { bridge.reveal(view, entryID: target.entryID) }
            }
            if findChanged { bridge.runFind(view, step: step, reveal: true) }
            return
        }
        let same = bridge.identity == identity, appended = entryCount > bridge.entryCount
        let incoming = opensTallIncomingAtStart && same && appended && !revealNewEntry ? patchable?.blocks.last?.id : nil
        if same, !bridge.loading, let patchable, let shown = bridge.blocks, bridge.head == patchable.head,
           let operations = DiscussionPatch.operations(from: shown, to: patchable.blocks), operations.count <= 200 {
            let expected = patchable.blocks.map(\.id)
            bridge.entryCount = entryCount; bridge.html = html; bridge.blocks = patchable.blocks
            bridge.mentions.show(html, on: mentionHost, in: view)
            bridge.patches += 1
            let generation = bridge.patches
            if appended, revealNewEntry || incoming != nil, let window = stack.window {
                bridge.replyViewport = (stack.convert(stack.bounds, to: nil).maxY, window.frame.size)
            }
            let expand = bridge.pendingExpand; bridge.pendingExpand = nil
            view.evaluateJavaScript(DiscussionPatch.script(DiscussionPatch.map(operations, bridge.mentions.fill), container: "thread", reveal: appended && revealNewEntry, incoming: incoming, expansion: expand?.position)) { value, _ in
                if generation == bridge.patches { bridge.replyViewport = nil }
                if value as? [String] == expected {
                    if let expand, expand.keyboard, bridge.identity == identity { bridge.highlightAfterExpand(view, next: expand.position.next) }
                    return
                }
                // The page must now hold exactly the expected blocks. Anything else
                // (a missing block, an interrupted load) reloads the latest content.
                guard bridge.identity == identity else { return }
                bridge.pendingExpand = expand
                bridge.patchFailures += 1
                #if DEBUG
                NSLog("ymux discussion patch \(generation) did not apply; reloading")
                #endif
                if let target, bridge.target == target { bridge.anchor = target.entryID }
                bridge.blocks = nil; bridge.scroll = -1; bridge.incomingStart = incoming; bridge.loading = true
                bridge.load(view)
            }
            if let target { bridge.reveal(view, entryID: target.entryID) }
            if bridge.find != nil || findChanged { bridge.runFind(view, step: step, reveal: findChanged) }
            return
        }
        // Another goal's page in a loaded page with the same appearance (#270): replace the
        // thread and place the view in one script, so the next frame is the new page where
        // it opens. A load would show the last page or nothing until it finishes, then paint
        // the new page at its top before the scroll.
        if !same, let patchable, bridge.switchInPlace(view, identity: identity, head: patchable.head, blocks: patchable.blocks, html: html, entryCount: entryCount, anchor: target?.entryID, bottom: opensAtBottom, waitForViewport: handle != nil) {
            if bridge.find != nil || findChanged { bridge.runFind(view, step: 0, reveal: true) }
            return
        }
        if let target { bridge.anchor = target.entryID }
        if findChanged { bridge.revealFind = true }
        if !same {
            // Another page in the same view (the goal page stays across goals, #268): nothing
            // the last one asked for, an anchor, a pending expansion or a ←/→ highlight, applies.
            bridge.anchor = target?.entryID; bridge.pendingExpand = nil
            (view as? ReadOnlyWebView)?.highlighted = nil
            // Hidden until it has been scrolled into place: a new page first paints at its top
            // (the brief, "Show earlier"), and the last goal's page would stay meanwhile.
            bridge.hide(view)
        }
        bridge.identity = identity; bridge.entryCount = entryCount; bridge.html = html
        bridge.head = patchable?.head; bridge.blocks = patchable?.blocks; bridge.loading = true
        let next = html
        // With an explicit anchor the old offset is irrelevant. Start this load immediately:
        // otherwise the shorter remote snapshot can finish and consume the new anchor first.
        if same, bridge.anchor == nil {
            view.evaluateJavaScript("({y:window.scrollY,near:window.innerHeight+window.scrollY>=document.body.scrollHeight-100})") { value, _ in
                guard bridge.html == next, bridge.identity == identity else { return }
                let position = value as? [String: Any]
                // An explicit expansion takes precedence over this fallback in didFinish.
                let follow = appended && revealNewEntry || position?["near"] as? Bool == true
                bridge.scroll = follow ? -1 : (position?["y"] as? Double ?? 0)
                bridge.incomingStart = follow ? incoming : nil
                bridge.load(view)
            }
        } else {
            PerfMarks.mark("web.load")
            bridge.scroll = opensAtBottom ? -1 : 0; bridge.incomingStart = nil
            bridge.load(view)
        }
    }
    final class Bridge: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        var html = "", identity = "", entryCount = 0
        /// The blocks the page holds (or is loading), for patching; nil forces a reload.
        var head: NextThreadHTML.Head?, blocks: [DiscussionPatch.Block]?
        var loading = false, patches = 0, patchFailures = 0
        /// The page's goal links and bare goal IDs (#478). `html` and `blocks` keep their placeholders.
        let fileMenu = WebFileMenu()
        let mentions = GoalMentionPage()
        var mentionHost: (any WorkspaceHost)?
        override init() {
            super.init()
            mentions.busy = { [weak self] in self?.loading != false }
        }
        /// A reload paints at the top before didFinish can scroll, and discards the selection.
        /// Keep the live DOM and let any concurrent entry changes use the usual patch path.
        func updateColors(_ next: NextThreadHTML.Head, html updatedHTML: String? = nil, in view: WKWebView) {
            guard !loading, let head, head.base == next.base, head.colors != next.colors, let blocks else { return }
            self.head = next
            html = updatedHTML ?? NextThreadHTML.Thread(head: next, blocks: blocks).html
            view.callAsyncJavaScript("document.getElementById('thread-colors').textContent = colors",
                                     arguments: ["colors": next.colors], in: nil, in: .defaultClient, completionHandler: nil)
        }
        private var navigation: WKNavigation?
        /// Loads `html`, with what its goal mentions are now.
        func load(_ view: WKWebView) {
            resetPlacement(view)
            mentions.show(html, on: mentionHost, in: view)
            navigation = view.loadHTMLString(mentions.fill(html), baseURL: nil)
        }
        /// For a spare view (#270): it holds a prepared page that WebKit has put on screen.
        var ready = false
        /// Called after each finished load (the stack warms its spare view from the first).
        var onLoaded: (() -> Void)?
        /// Counts `hide` calls, so only the latest page's load shows the view again.
        private var hidden = 0, hiddenShown = 0, showRequest = 0
        private var revealWait: Task<Void, Never>?

        /// The feed and discussion use the same main thread. On a goal switch
        /// let the hidden discussion finish first, with a bound for covered windows.
        func waitForReveal() async {
            guard hiddenShown < hidden else { return }
            if revealWait == nil {
                revealWait = Task { try? await Task.sleep(for: .milliseconds(40)) }
            }
            await revealWait?.value
        }

        var assets: URL?, scroll: Double = 0
        var incomingStart: String?
        var target: LedgerScrollTarget?, anchor: String?
        var targetHighlighted = false
        var find: LedgerFind?, findIndex = LedgerFindScript.firstMatch, revealFind = false
        var onChoice: ((String, Int, [String]) -> Void)?
        var replyViewport: (top: CGFloat, windowSize: CGSize)?
        func resetPlacement(_ view: WKWebView) {
            replyViewport = nil
            guard let stack = view.superview as? LedgerStack, view === stack.current else { return }
            stack.resetViewport()
        }
        var onAction: ((String, String, String) -> Void)?
        var onFindEdge: ((Int) -> Void)?
        var fetchAsset: (@MainActor (String) async -> Bool)?
        var onAttachmentError: ((String) -> Void)?
        var onLink: ((URL) -> Void)?
        /// Requests the page stopped: answering one raises an exception.
        private var stopped: Set<ObjectIdentifier> = []
        struct Expansion {
            let position: (next: String, top: Double)
            let keyboard: Bool
        }
        var pendingExpand: Expansion?
        func reveal(_ view: ReadOnlyWebView, entryID: String) {
            view.highlighted = nil
            view.evaluateJavaScript(DiscussionPatch.revealScript(entryID, highlight: targetHighlighted), completionHandler: nil)
        }
        /// Capture the first post below the gap before either a click or Return changes the page.
        func expand(_ view: WKWebView, keyboard: Bool) {
            let page = identity
            let script = """
            (()=>{const gap=document.querySelector('\(keyboard ? "#gap.target" : "#gap")');
            const link=gap?.querySelector('a'),post=gap?.nextElementSibling;
            if(!link||!post)return null;
            return {href:link.getAttribute('href'),next:post.id,top:post.getBoundingClientRect().top}})()
            """
            view.evaluateJavaScript(script) { [weak self] value, _ in
                guard let self, self.identity == page, let found = value as? [String: Any],
                      let link = found["href"] as? String, let url = URL(string: link),
                      let next = found["next"] as? String, let top = found["top"] as? Double else { return }
                self.pendingExpand = Expansion(position: (next, top), keyboard: keyboard)
                self.open(url)
            }
        }
        /// After Return, ← continues up from the newest loaded post.
        func highlightAfterExpand(_ view: WKWebView, next: String) {
            view.evaluateJavaScript(DiscussionPatch.highlightAfterExpandScript(next: next)) { value, _ in
                (view as? ReadOnlyWebView)?.highlighted = value as? String
            }
        }
        func runFind(_ view: WKWebView, step: Int, reveal: Bool) {
            let request = find, identity = identity
            let query = request?.query ?? "", entry = request?.entryID
            // Nothing to show yet: this only clears earlier highlights.
            guard let entry, !query.isEmpty else { view.evaluateJavaScript(LedgerFindScript.source("", index: -1, step: 0, reveal: false), completionHandler: nil); return }
            view.evaluateJavaScript(LedgerFindScript.source(query, within: "entry-" + entry, index: findIndex, step: step, reveal: reveal)) { [weak self] value, _ in
                guard let self, self.find == request, self.identity == identity, let result = value as? [NSNumber], result.count == 3 else { return }
                self.findIndex = result[1].intValue
                if result[2].intValue != 0, step != 0 { self.onFindEdge?(step) }
            }
        }
        /// Shows another page (a goal switch) in the loaded document, without a load (#270):
        /// `DiscussionPatch.replaceScript` replaces the thread and places the view in one task,
        /// so the next frame WebKit paints is the new page where it opens. Returns false, doing
        /// nothing, when the document isn't ready for it (still loading, or another appearance);
        /// the caller then loads the page. `presented` runs once the images on screen have loaded
        /// (at most 120 ms) and WebKit has put the new page on screen, or after 250 ms, or at once when the
        /// page had to be loaded instead.
        func switchInPlace(_ view: WKWebView, identity: String, head: NextThreadHTML.Head, blocks: [DiscussionPatch.Block], html: String, entryCount: Int,
                           anchor: String?, bottom: Bool, waitForViewport: Bool = false, presented: (() -> Void)? = nil) -> Bool {
            guard !loading, self.blocks != nil, self.head == head else { return false }
            let expected = blocks.map(\.id)
            resetPlacement(view)
            self.identity = identity; self.entryCount = entryCount; self.html = html; self.blocks = blocks
            self.anchor = nil; pendingExpand = nil; revealFind = false; incomingStart = nil
            mentions.show(html, on: mentionHost, in: view)
            let filled = blocks.map { DiscussionPatch.Block(id: $0.id, html: mentions.fill($0.html)) }
            (view as? ReadOnlyWebView)?.highlighted = nil
            patches += 1
            let generation = patches
            var done = false
            let finish = { if !done { done = true; presented?() } }
            if waitForViewport { hide(view) }
            let opening = hidden
            view.evaluateJavaScript(DiscussionPatch.replaceScript(filled, container: "thread", anchor: anchor, bottom: bottom, highlight: targetHighlighted)) { [weak self, weak view] value, _ in
                PerfMarks.mark("web.scrolled")
                if !waitForViewport { PerfMarks.mark("web.revealed") }
                guard let self, let view else { finish(); return }
                guard value as? [String] != expected else {
                    if waitForViewport, self.hidden == opening { self.show(view) }
                    guard presented != nil else { return }
                    // A hidden page is shown when it's final: the images on screen loaded (they'd shift it).
                    view.callAsyncJavaScript(DiscussionPatch.imagesReadyScript(limit: 120), in: nil, in: .page) { [weak view] _ in
                        PerfMarks.mark("web.images")
                        guard let view else { finish(); return }
                        LedgerStack.afterPresentation(view) { PerfMarks.mark("web.presented"); finish() }
                    }
                    return
                }
                finish()
                guard self.identity == identity, self.patches == generation else { return }
                // Anything else than the expected blocks: load the page as for a new view.
                self.patchFailures += 1
                self.blocks = nil; self.anchor = anchor; self.scroll = bottom ? -1 : 0; self.loading = true
                self.hide(view)
                self.load(view)
            }
            if presented != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { finish() } }
            return true
        }
        func hide(_ view: WKWebView) {
            revealWait?.cancel()
            revealWait = nil
            hidden += 1
            view.alphaValue = 0
        }
        /// Waits for the opening scroll and the native viewport to be painted together.
        /// SwiftUI may resize the view again when it lays out the new goal's panels and composer.
        func show(_ view: WKWebView, now: Bool = false, preparedSize: CGSize? = nil) {
            guard hiddenShown < hidden else { return }
            showRequest += 1
            let generation = hidden, request = showRequest, size = view.bounds.size
            let reveal = { [weak self, weak view] in
                guard let self, let view, self.showRequest == request, generation == self.hidden,
                      self.hiddenShown < generation, (view as? ReadOnlyWebView)?.isSpare != true else { return }
                if !now, size != view.bounds.size { self.show(view); return }
                self.hiddenShown = generation; view.alphaValue = 1; PerfMarks.mark("web.revealed")
                self.revealWait?.cancel()
                self.revealWait = nil
            }
            if now { reveal(); return }
            if let preparedSize {
                // A warmed page at the right size already has its final WebKit frame.
                // Let AppKit apply the new goal's layout before reusing that frame.
                DispatchQueue.main.async { [weak self, weak view] in
                    guard let self, let view, self.showRequest == request, generation == self.hidden,
                          (view as? ReadOnlyWebView)?.isSpare != true else { return }
                    view.window?.contentView?.layoutSubtreeIfNeeded()
                    guard self.showRequest == request, generation == self.hidden else { return }
                    self.show(view, now: preparedSize == view.bounds.size)
                }
                return
            }
            LedgerStack.afterPresentation(view, then: reveal)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { reveal() }
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation else { return }
            PerfMarks.mark("web.finish")
            defer { show(webView); if !webView.isLoading { onLoaded?() } }
            loading = webView.isLoading
            if !loading { mentions.settled() }
            if let expand = pendingExpand {
                pendingExpand = nil
                webView.evaluateJavaScript(DiscussionPatch.restoreExpansionScript(next: expand.position.next, top: expand.position.top), completionHandler: nil)
                if expand.keyboard { highlightAfterExpand(webView, next: expand.position.next) }
            } else if let anchor, let view = webView as? ReadOnlyWebView { self.anchor = nil; reveal(view, entryID: anchor) }
            else {
                let position = scroll < 0 ? DiscussionPatch.latestScript(startOf: incomingStart) : "window.scrollTo(0,\(scroll))"
                webView.evaluateJavaScript(position) { _, _ in PerfMarks.mark("web.scrolled") }
            }
            incomingStart = nil
            // A reload (new entry, expansion) keeps the search; it moves the view
            // only when the search itself changed.
            if find != nil { runFind(webView, step: 0, reveal: revealFind) }
            revealFind = false
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loading = webView.isLoading; if !loading { blocks = nil; show(webView, now: true) } }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loading = webView.isLoading; if !loading { blocks = nil; show(webView, now: true) } }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url else { decisionHandler(navigationAction.request.url?.scheme == "about" ? .allow : .cancel); return }
            decisionHandler(.cancel)
            if url.scheme == "ymux-ledger", url.host == "expand" { expand(webView, keyboard: false) }
            else { open(url, in: webView) }
        }
        /// A link in the page: an app action, an attachment or an outside URL.
        func open(_ url: URL, in webView: WKWebView? = nil, copyBoard: NSPasteboard = .general) {
            if url.scheme == "ymux-ledger", let operation = url.host, ["reply", "complete", "edit", "delete", "expand", "copy"].contains(operation),
               let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let id = parts.queryItems?.first(where: { $0.name == "goal" })?.value,
               let action = parts.queryItems?.first(where: { $0.name == "action" })?.value {
                guard operation == "copy" else { onAction?(operation, id, action); return }
                guard identity == id, let mentionHost, GoalActions.copyLink(mentionHost, id, entryID: action, to: copyBoard) else { return }
                webView?.callAsyncJavaScript("""
                    const link = document.getElementById('entry-' + entry)?.querySelector('.copy-link');
                    if (!link) return;
                    clearTimeout(link.reset);
                    link.classList.add('copied');
                    link.textContent = 'Copied';
                    link.reset = setTimeout(() => {
                        link.classList.remove('copied');
                        link.textContent = 'Copy link';
                    }, 1400);
                    """, arguments: ["entry": action], in: nil, in: .page, completionHandler: nil)
            }
            else if let guide = LedgerMarkdown.reviewGuideID(url) { NotificationCenter.default.post(name: .openReviewGuide, object: guide) }
            else if let goal = GoalReference.target(url) { GoalMentionHosts.shared.open(goal) }
            else if TriggerLinks.open(url) {}
            else if let assets, let file = LedgerMarkdown.attachmentFile(url, directory: assets) { NSWorkspace.shared.open(file) }
            else if let assets, url.scheme == "ymux-asset", url.host == "file", let fetchAsset {
                let path = String(url.path.dropFirst()), onError = onAttachmentError
                Task { @MainActor in
                    guard await fetchAsset(path), let file = LedgerMarkdown.attachmentFile(url, directory: assets) else {
                        onError?("Couldn't download this attachment. Check the host connection and try again.")
                        return
                    }
                    NSWorkspace.shared.open(file)
                }
            }
            else if let safe = LedgerMarkdown.clickedLink(url) {
                if let onLink { onLink(safe) } else { LocalLinks.open(safe) }
            }
        }
        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            if KaTeX.answer(urlSchemeTask) { return }
            if let assets, let url = urlSchemeTask.request.url, LedgerMarkdown.assetImageFile(url, directory: assets) == nil, let fetchAsset {
                // Not mirrored yet: fetch it from the goal's host, then answer.
                let id = ObjectIdentifier(urlSchemeTask), path = String(url.path.dropFirst())
                Task { @MainActor in
                    _ = await fetchAsset(path)
                    guard !self.stopped.contains(id) else { self.stopped.remove(id); return }
                    self.serve(urlSchemeTask)
                }
                return
            }
            serve(urlSchemeTask)
        }
        private func serve(_ urlSchemeTask: WKURLSchemeTask) {
            do {
                guard let assets, let url = urlSchemeTask.request.url, let file = LedgerMarkdown.assetImageFile(url, directory: assets) else { throw YmuxError.message("Image unavailable") }
                let data = try Data(contentsOf: file)
                urlSchemeTask.didReceive(URLResponse(url: url, mimeType: "image/png", expectedContentLength: data.count, textEncodingName: nil))
                urlSchemeTask.didReceive(data); urlSchemeTask.didFinish()
            } catch { urlSchemeTask.didFailWithError(error) }
        }
        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) { stopped.insert(ObjectIdentifier(urlSchemeTask)) }
    }
}

/// The discussion's views (#270): the one shown, and for a goal page a spare one, hidden, holding
/// a page in the same document setup. A goal switch prepares the next goal's page in the spare
/// (`prepare`): it's shown at alpha 0, the page replaced and scrolled in place, and once WebKit has
/// put it on screen the window switches. The update that changes the title and panels also swaps
/// the views (`flip`). The prepared discussion becomes visible when its native viewport settles.
final class LedgerStack: NSView {
    private(set) var current: ReadOnlyWebView
    private(set) var currentBridge: LedgerWebView.Bridge
    private(set) var spare: ReadOnlyWebView?
    private(set) var spareBridge: LedgerWebView.Bridge?
    /// Whether to wait for WebKit's presentation callback (private API) before a switch, or only
    /// for two animation frames (with the 250 ms timer). The perf probe turns it off to check that path.
    static let presentationCallback: Bool = {
        #if DEBUG || YMUX_PROBE
        return ProcessInfo.processInfo.environment["YMUX_PERF_NO_PRESENTATION_CALLBACK"] == nil
        #else
        return true
        #endif
    }()
    /// Waits for a WebKit commit. The callers also set a deadline for covered windows.
    static func afterPresentation(_ view: WKWebView, then: @escaping () -> Void) {
        let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        if presentationCallback, view.responds(to: selector) {
            let block: @convention(block) () -> Void = { then() }
            view.perform(selector, with: block)
        } else {
            view.callAsyncJavaScript("await new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(()=>r(1))))", in: nil, in: .defaultClient) { _ in then() }
        }
    }
    /// Both views use one store, so WebKit can keep them in one process.
    private let store = WKWebsiteDataStore.nonPersistent()
    private let listener = PageListener()
    private weak var panel: AgentPanelSelection?
    private var appPage: InlineAppPage?
    /// The stacks with spare views, for theme changes (#496).
    private static let all = NSHashTable<LedgerStack>.weakObjects()
    /// Those in windows on screen. A covered window may not draw, so its pages would never be ready.
    static var onScreen: [LedgerStack] {
        all.allObjects.filter { $0.window?.occlusionState.contains(.visible) == true && !$0.isHiddenOrHasHiddenAncestor }
    }
    init(bridge: LedgerWebView.Bridge, spare wantsSpare: Bool) {
        currentBridge = bridge
        current = ReadOnlyWebView(frame: .zero, configuration: Self.configuration(bridge, store: store, listener: listener))
        super.init(frame: .zero)
        clipsToBounds = true
        add(current, bridge: bridge)
        listener.stack = self
        if wantsSpare {
            bridge.onLoaded = { [weak self] in self?.pageLoaded() }
            Self.all.add(self)
        }
    }
    /// Receives messages from the app's scripts in the two discussion views.
    final class PageListener: NSObject, WKScriptMessageHandler {
        weak var stack: LedgerStack?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                if message.name == "ymuxLedgerChoice" { stack?.choiceClicked(message) }
                else { stack?.appClicked(message) }
            }
        }
    }
    private func choiceClicked(_ message: WKScriptMessage) {
        guard message.webView === current, message.frameInfo.isMainFrame, message.world == .defaultClient,
              let fields = message.body as? [String], fields.count >= 4,
              fields[0] == currentBridge.identity, let index = Int(fields[2]) else { return }
        currentBridge.onChoice?(fields[1], index, Array(fields.dropFirst(3)))
    }

    private var previousViewport: (top: CGFloat, windowSize: CGSize)?
    private var placement = 0
    private weak var viewportClip: CALayer?

    // A header can change without any change to the representable's inputs.
    // Remember the actual layout, including the first one after a page switch.
    override func layout() {
        super.layout()
        rememberViewport()
    }

    private func rememberViewport() {
        previousViewport = window.map { (convert(bounds, to: nil).maxY, $0.frame.size) }
    }

    /// When a panel opens above the discussion, keep the previous paint at its
    /// window position until WebKit presents the new one. A composer resize
    /// doesn't move the top, and a new window size or width can reflow the text.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        let reply = currentBridge.replyViewport
        let previous = reply ?? previousViewport
        rememberViewport()
        guard let previous, let next = previousViewport, previous.windowSize == next.windowSize,
              !currentBridge.loading, currentBridge.blocks != nil, oldSize.width == bounds.width,
              oldSize.height != bounds.height, previous.top != next.top,
              reply != nil || previous.top - next.top == oldSize.height - bounds.height else {
            super.resizeSubviews(withOldSize: oldSize)
            if current.frame != bounds { finishPlacement() }
            return
        }
        if reply != nil {
            super.resizeSubviews(withOldSize: oldSize)
            let offset = previous.top - next.top
            // A followed post (including a tall one opened at its start) needs
            // no adjustment. A new post still below the viewport means history.
            if offset > 0 {
                current.evaluateJavaScript("""
                    if (document.querySelector('#thread > :last-child')?.getBoundingClientRect().top >= innerHeight) {
                        if (window.__ymuxPin) window.__ymuxPin.end = false;
                        window.scrollBy(0,\(offset - current.frame.minY));
                    }
                    """, completionHandler: nil)
            }
            holdFrame(at: offset)
            return
        }

        // Find, notices and panel changes without an append. The bottom edge is
        // fixed. Measure from the actual web frame: a rapid toggle may reverse
        // a grow that hasn't been applied yet, or a shrink that's still held.
        spare?.frame = bounds
        let delta = current.bounds.height - bounds.height
        if delta < 0 {
            grow(by: -delta)
        } else {
            if delta > 0 {
                current.setFrameSize(bounds.size)
                current.evaluateJavaScript("""
                    if (window.__ymuxPin?.end) window.scrollTo(0,document.documentElement.scrollHeight);
                    else if (scrollY > 0) window.scrollBy(0,\(delta));
                    """, completionHandler: nil)
            }
            holdFrame(at: current.frame.minY + delta)
        }
    }

    private func grow(by height: CGFloat) {
        // WebKit clamps the old paint to the new end immediately on grow.
        // Keep the bottom-aligned frame until we know how much of the move
        // that clamp will cover. At the end it covers the entire change.
        // Escape can beat the scroll event from a match's scrollIntoView.
        // Read the actual gap before resizing, using pinScript's end tolerance.
        let ticket = beginPlacement()
        current.evaluateJavaScript("""
            (() => {
                const gap = document.documentElement.scrollHeight - innerHeight - scrollY;
                if (gap <= 2) return 0;
                if (window.__ymuxPin) window.__ymuxPin.end = false;
                return scrollY > 0 ? gap : 0;
            })()
            """) { [weak self] value, _ in
            guard let self, self.placement == ticket else { return }
            guard let gap = value as? Double, gap > 0 else {
                self.finishPlacement()
                return
            }
            let shift = min(height, gap)
            self.current.setFrameSize(self.bounds.size)
            self.current.evaluateJavaScript("window.scrollBy(0,-\(shift))", completionHandler: nil)
            self.holdFrame(at: self.current.frame.minY - shift)
        }
    }

    private func holdFrame(at offset: CGFloat) {
        if offset > 0, viewportClip == nil {
            // The stack clips the top under the new panel. WebKit's viewport layer
            // already has the smaller size and would also cut off the old bottom.
            viewportClip = current.layer?.sublayers?.first { $0.frame == current.bounds && $0.masksToBounds }
            viewportClip?.masksToBounds = false
        }
        current.setFrameOrigin(NSPoint(x: 0, y: offset))
        let ticket = beginPlacement()
        Self.afterPresentation(current) { [weak self] in
            guard let self, self.placement == ticket else { return }
            self.finishPlacement()
        }
    }

    private func beginPlacement() -> Int {
        placement += 1
        // Covered windows may not present a frame. Use the same fallback as a goal switch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, placement] in
            guard let self, self.placement == placement else { return }
            self.finishPlacement()
        }
        return placement
    }

    fileprivate func resetViewport() {
        previousViewport = nil
        finishPlacement()
        needsLayout = true
    }

    private func finishPlacement() {
        placement += 1
        viewportClip?.masksToBounds = true
        viewportClip = nil
        if current.frame != bounds { current.frame = bounds }
    }

    #if DEBUG || YMUX_PROBE
    func hasApp(on surface: InlineApp.Surface) -> Bool {
        !currentBridge.loading && appPage?.apps.values.contains(where: { $0.ref.surface == surface }) == true
    }
    #endif

    private func appClicked(_ message: WKScriptMessage) {
        guard message.webView === current, message.frameInfo.isMainFrame, message.world == .defaultClient,
              !currentBridge.loading, window != nil, !isHiddenOrHasHiddenAncestor,
              let fields = message.body as? [String], fields.count == 2,
              let panel, let page = appPage, let app = page.apps[fields[0]], app.block.snapshot == fields[1] else { return }
        if panel.source === self, panel.mode.app?.ref == app.ref, panel.mode.app?.block == app.block { return }
        panel.select(.app(InlineAppController(ref: app.ref, block: app.block, snapshot: fields[1], page: page)), from: self)
    }

    func updateApps(_ page: InlineAppPage?, identity: String, panel next: AgentPanelSelection?) {
        defer { panel = next; appPage = page }
        guard let panel, panel.source === self, let controller = panel.mode.app else { return }
        let same = panel === next && currentBridge.identity == identity && controller.page.host === page?.host
        if same, let page, page.apps[controller.ref.key]?.block == controller.block {
            controller.setTheme(page.theme)
            controller.page = page
            return
        }
        // A replacement snapshot, deletion or departing page. Stop now, and change
        // SwiftUI state after updateNSView, only if the same app is still selected.
        controller.stop()
        Task { @MainActor [weak self] in
            guard panel.mode.app === controller else { return }
            guard same, let self, self.panel === panel, let page = self.appPage,
                  let app = page.apps[controller.ref.key], let snapshot = app.block.snapshot else {
                panel.dismissApp()
                return
            }
            panel.select(.app(InlineAppController(ref: app.ref, block: app.block, snapshot: snapshot, page: page)), from: self)
        }
    }

    func markApp(_ key: String?) {
        current.callAsyncJavaScript("window.ymuxShowingApp?.(key)", arguments: ["key": key ?? ""], in: nil, in: .defaultClient, completionHandler: nil)
    }

    private func pageLoaded() {
        rememberViewport()
        if panel?.source === self { markApp(panel?.mode.app?.ref.key) }
        refreshSpare()
    }

    required init?(coder: NSCoder) { fatalError() }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        followAppearance()
    }
    /// A theme change between light and dark shows its page in the new appearance before the
    /// window has it (#496). Once the window has it too, the views inherit it again.
    func followAppearance() {
        for view in [current, spare].compactMap({ $0 }) where view.appearance?.isDark == effectiveAppearance.isDark {
            view.appearance = nil
        }
    }
    override func accessibilityChildren() -> [Any]? { [current] }
    private static func configuration(_ bridge: LedgerWebView.Bridge, store: WKWebsiteDataStore, listener: PageListener) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        bridge.fileMenu.install(in: configuration.userContentController)
        configuration.websiteDataStore = store
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(bridge, forURLScheme: "ymux-asset")
        configuration.userContentController.addUserScript(WKUserScript(source: InlineAppMarkup.buttonScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.add(listener, contentWorld: .defaultClient, name: "ymuxOpenApp")
        configuration.userContentController.addUserScript(WKUserScript(source: NextThreadHTML.contextCardPlacement, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.addUserScript(WKUserScript(source: LedgerChoiceScript.source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.add(listener, contentWorld: .defaultClient, name: "ymuxLedgerChoice")
        return configuration
    }
    private func add(_ view: ReadOnlyWebView, bridge: LedgerWebView.Bridge) {
        view.navigationDelegate = bridge
        view.setValue(false, forKey: "drawsBackground")
        view.frame = bounds; view.autoresizingMask = [.width, .height]
        addSubview(view)
    }
    /// After the shown page loads: makes the spare (the same page, hidden, so a later switch can
    /// replace it in place), or loads the shown page into an idle spare whose appearance (theme,
    /// text size, width) is no longer the shown page's, which switches in place require.
    private func refreshSpare() {
        guard !currentBridge.html.isEmpty, !currentBridge.loading else { return }
        let view: ReadOnlyWebView, bridge: LedgerWebView.Bridge
        if let spare, let spareBridge {
            guard spare.isHidden, !spareBridge.loading, spareBridge.head != currentBridge.head else { return }
            view = spare; bridge = spareBridge
        } else {
            bridge = LedgerWebView.Bridge()
            view = ReadOnlyWebView(frame: bounds, configuration: Self.configuration(bridge, store: store, listener: listener))
            add(view, bridge: bridge)
            view.isHidden = true; view.isSpare = true
            spare = view; spareBridge = bridge
            bridge.onLoaded = { [weak self] in self?.pageLoaded() }
        }
        bridge.ready = false
        bridge.assets = currentBridge.assets; bridge.onAction = currentBridge.onAction
        bridge.identity = currentBridge.identity; bridge.html = currentBridge.html; bridge.head = currentBridge.head; bridge.blocks = currentBridge.blocks
        bridge.entryCount = currentBridge.entryCount; bridge.loading = true; bridge.scroll = -1
        bridge.mentionHost = currentBridge.mentionHost
        bridge.load(view)
    }
    /// Prepares goal `identity`'s page (as a new page opens it) in the spare view and calls `then`
    /// once it's on screen (at alpha 0), so the window can switch. False, without calling `then`,
    /// when the spare isn't ready for it.
    func prepare(identity: String, thread: NextThreadHTML.Thread, entryCount: Int, assets: URL?, host: (any WorkspaceHost)? = nil, then: @escaping () -> Void) -> Bool {
        guard let spare, let bridge = spareBridge, window != nil, !isHiddenOrHasHiddenAncestor else { return false }
        ThemeChange.release(self)
        bridge.ready = false; bridge.assets = assets; bridge.mentionHost = host
        spare.alphaValue = 0; spare.isHidden = false
        return bridge.switchInPlace(spare, identity: identity, head: thread.head, blocks: thread.blocks, html: thread.html, entryCount: entryCount,
                                    anchor: nil, bottom: true) { [weak bridge] in bridge?.ready = true; then() }
    }
    /// Shows the spare's prepared page and hides the other view, which becomes the spare. `now`
    /// (a theme change) shows it in this update; a goal switch waits for the new goal's layout.
    func flip(now: Bool = false) {
        guard let spare, let bridge = spareBridge else { return }
        let old = current, oldBridge = currentBridge
        oldBridge.resetPlacement(old)
        let focused = window?.firstResponder === old
        current = spare; currentBridge = bridge
        self.spare = old; spareBridge = oldBridge
        bridge.ready = false; oldBridge.ready = false
        oldBridge.mentions.stop()
        current.isSpare = false; current.isHidden = false
        old.isSpare = true; old.alphaValue = 0; old.isHidden = true
        bridge.hide(current); bridge.show(current, now: now, preparedSize: current.bounds.size)
        if focused { window?.makeFirstResponder(current) }
        if appPage != nil { markApp(panel?.source === self ? panel?.mode.app?.ref.key : nil) }
    }
}

/// A window's goal discussion, for switching goals in two steps (#270): see `LedgerStack`.
@MainActor final class DiscussionHandle {
    weak var stack: LedgerStack?
    func waitForReveal() async { await stack?.currentBridge.waitForReveal() }
    func show(identity: String, thread: NextThreadHTML.Thread, entryCount: Int, assets: URL?, host: (any WorkspaceHost)? = nil, then: @escaping () -> Void) -> Bool {
        stack?.prepare(identity: identity, thread: thread, entryCount: entryCount, assets: assets, host: host, then: then) ?? false
    }
}
