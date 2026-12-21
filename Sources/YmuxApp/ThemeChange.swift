import AppKit
import WebKit
import YmuxCore

/// A theme change (#496). WebKit paints a new color sheet from its own process, after AppKit and
/// Ghostty have shown the rest of the window, so the discussion's cards used to change late.
/// Instead, each discussion on screen is first rebuilt in the new colors in its spare view (#270),
/// where the reader is, and the theme is applied once WebKit has put that page on screen. The
/// `updateNSView` of that update shows the spare (`LedgerStack.flip`) and updates the terminals,
/// so they change with the window.
///
/// Between light and dark the spare is drawn in the new appearance (its own `appearance`, which
/// WebKit's `prefers-color-scheme`, `color-scheme` and scroll bars follow) before the window has
/// it; the view inherits the window's again once that has changed (`LedgerStack.followAppearance`).
/// The theme is applied at once when no discussion can be prepared, and after `timeout` with the
/// discussions that aren't ready then changing in place.
@MainActor final class ThemeChange {
    /// The newest choice. An earlier one never applies its theme, even when its pages get ready.
    private static var latest: ThemeChange?
    private let apply: () -> Void
    private let flipped: () -> Void
    private var pages: [Page] = []
    private var applied = false

    /// Calls back once WebKit has put a view's page on screen, a preparation's last step. Tests
    /// replace it to hold a preparation just short of ready.
    static var presented: @MainActor (WKWebView, @escaping () -> Void) -> Void = { LedgerStack.afterPresentation($0, then: $1) }

    private init(apply: @escaping () -> Void, flipped: @escaping () -> Void) {
        self.apply = apply
        self.flipped = flipped
    }

    /// Chooses theme `id`, as the Appearance gallery does.
    static func choose(_ id: String, model: Coordinator) {
        var settings = model.state.settings
        guard settings.theme != id else { latest?.cancel(); latest = nil; return }
        settings.theme = id
        change(to: settings.workspaceTheme, in: LedgerStack.onScreen,
               apply: { [weak model] in model?.state.settings.theme = id },
               flipped: { [weak model] in if let model { TerminalRuntime.shared.applyAppearance(model.state.settings) } })
    }

    /// Prepares `stacks` in `theme`, then calls `apply`, which must change the theme their views
    /// show. `flipped` runs when the first of them shows its prepared page.
    static func change(to theme: WorkspaceTheme, in stacks: [LedgerStack], timeout: TimeInterval = 0.3,
                       apply: @escaping () -> Void, flipped: @escaping () -> Void = {}) {
        latest?.cancel()
        let change = ThemeChange(apply: apply, flipped: flipped)
        latest = change
        change.pages = stacks.compactMap { Page(stack: $0, theme: theme, change: change) }
        guard !change.pages.isEmpty else { change.finish(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak change] in change?.finish() }
    }

    /// Called by `LedgerWebView.updateNSView` before it updates the page: shows `stack`'s
    /// prepared page if the theme has been applied and the page is still the one to show.
    static func flip(_ stack: LedgerStack, identity: String, head: NextThreadHTML.Head, blocks: [DiscussionPatch.Block]) {
        guard let change = latest, change.applied, let index = change.pages.firstIndex(where: { $0.stack === stack }) else { return }
        let page = change.pages.remove(at: index)
        guard page.shows(identity: identity, head: head, blocks: blocks) else { page.discard(); return }
        page.flip()
        change.flipped()
    }

    /// A goal switch is about to use `stack`'s spare: the theme no longer waits for it.
    static func release(_ stack: LedgerStack) {
        guard let change = latest, let page = change.pages.first(where: { $0.stack === stack }) else { return }
        change.remove(page)
    }

    private func remove(_ page: Page) {
        page.discard()
        pages.removeAll { $0 === page }
        if !applied, pages.allSatisfy(\.ready) { finish() }
    }

    private func finish() {
        guard Self.latest === self, !applied else { return }
        applied = true
        for page in pages where !page.ready { page.discard() }
        pages.removeAll { !$0.ready }
        apply()
        guard !pages.isEmpty else { return }
        // A view that wasn't updated (it shows another page by now) only keeps its spare.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            pages.forEach { $0.discard() }
            pages = []
        }
    }

    private func cancel() {
        pages.forEach { $0.discard() }
        pages = []
    }

    /// One discussion: its shown view, and its spare rebuilt in the new colors where the reader is.
    @MainActor private final class Page {
        weak var stack: LedgerStack?
        weak var change: ThemeChange?
        let view: ReadOnlyWebView, bridge: LedgerWebView.Bridge
        let spare: ReadOnlyWebView, spareBridge: LedgerWebView.Bridge
        let identity: String, head: NextThreadHTML.Head, next: NextThreadHTML.Head
        let blocks: [DiscussionPatch.Block], find: LedgerFind?, size: CGSize
        let appearance: NSAppearance?
        private(set) var ready = false

        /// Nil when the page can't be prepared in place: a page with inline apps (their views
        /// belong to the shown page), one loading or between goals, or a spare that isn't idle.
        init?(stack: LedgerStack, theme: WorkspaceTheme, change: ThemeChange) {
            let view = stack.current, bridge = stack.currentBridge
            guard stack.window != nil, !view.isHidden, view.alphaValue > 0, stack.appPage?.apps.isEmpty != false,
                  !bridge.loading, bridge.pendingExpand == nil, bridge.replyViewport == nil,
                  let head = bridge.head, let blocks = bridge.blocks, head.recolored(theme) != head,
                  let spare = stack.spare, let spareBridge = stack.spareBridge, spare.isHidden, !spareBridge.ready,
                  !spareBridge.loading, spareBridge.blocks != nil, spareBridge.head?.base == head.base else { return nil }
            self.stack = stack; self.change = change
            self.view = view; self.bridge = bridge; self.spare = spare; self.spareBridge = spareBridge
            identity = bridge.identity; self.head = head; next = head.recolored(theme)
            self.blocks = blocks; find = bridge.find; size = view.bounds.size
            appearance = theme.appearance
            prepare()
        }

        /// Still preparing for the newest choice.
        private var live: Bool {
            guard let change, ThemeChange.latest === change, !change.applied else { return false }
            return change.pages.contains { $0 === self }
        }

        /// The shown page and both views are as they were when this started.
        private var unchanged: Bool {
            guard let stack else { return false }
            return stack.window != nil && stack.current === view && stack.spare === spare && stack.currentBridge === bridge
                && !bridge.loading && !spareBridge.loading && bridge.identity == identity && bridge.head == head
                && bridge.blocks == blocks && bridge.find == find && bridge.pendingExpand == nil
                && stack.appPage?.apps.isEmpty != false && view.bounds.size == size && spare.bounds.size == size
        }

        func shows(identity: String, head: NextThreadHTML.Head, blocks: [DiscussionPatch.Block]) -> Bool {
            ready && unchanged && identity == self.identity && head == next && blocks == self.blocks
                && spareBridge.identity == identity && spareBridge.head == next && spareBridge.blocks == blocks
        }

        private func fail() { change?.remove(self) }

        /// Reads where the reader is, rebuilds the page in the spare (unhidden at alpha 0, so
        /// WebKit draws it) and puts it there, then waits for WebKit to put it on screen.
        private func prepare() {
            view.evaluateJavaScript(Self.capture) { [weak self] state, _ in
                guard let self, live else { return }
                guard let state = state as? [String: Any], unchanged else { fail(); return }
                spareBridge.assets = bridge.assets; spareBridge.mentionHost = bridge.mentionHost
                spareBridge.target = bridge.target; spareBridge.targetHighlighted = bridge.targetHighlighted
                spareBridge.find = find; spareBridge.findIndex = bridge.findIndex
                spare.alphaValue = 0; spare.isHidden = false
                // Between light and dark, in the new appearance before the window has it.
                if spare.effectiveAppearance.isDark != appearance?.isDark { spare.appearance = appearance }
                spareBridge.updateColors(next, in: spare)
                guard spareBridge.switchInPlace(spare, identity: identity, head: next, blocks: blocks,
                                                html: NextThreadHTML.Thread(head: next, blocks: blocks).html,
                                                entryCount: bridge.entryCount, anchor: nil, bottom: false) else { fail(); return }
                if let ring = state["ring"] as? [Any], let id = ring.first as? String {
                    spare.evaluateJavaScript(DiscussionPatch.ringScript(id, transient: ring.last as? Bool == true), completionHandler: nil)
                }
                if find != nil { spareBridge.runFind(spare, step: 0, reveal: false) }
                spare.callAsyncJavaScript(Self.restore, arguments: ["state": state], in: nil, in: .page) { [weak self] result in
                    guard let self, live else { return }
                    guard case .success = result, unchanged else { fail(); return }
                    ThemeChange.presented(spare) { [weak self] in
                        guard let self, live else { return }
                        guard unchanged, spareBridge.head == next, spareBridge.blocks == blocks else { fail(); return }
                        ready = true
                        if let change, change.pages.allSatisfy(\.ready) { change.finish() }
                    }
                }
            }
        }

        func flip() {
            guard let stack else { return }
            let highlighted = view.highlighted
            stack.flip(now: true)
            spare.highlighted = highlighted
            stack.followAppearance()
            // The old view is the spare now; a goal switch needs it in the shown colors.
            bridge.updateColors(next, in: view)
        }

        /// Hides the spare again, in the shown page's colors.
        func discard() {
            guard let stack, stack.spare === spare else { return }
            spare.isHidden = true
            spare.appearance = nil
            if let shown = stack.currentBridge.head { spareBridge.updateColors(shown, in: spare) }
        }

        /// The view's place (the first block on screen, or the end it follows) and what the reader
        /// changed in the page: open sections, choices, the highlighted message and the selection.
        private static let capture = """
            (() => {
                const root = document.getElementById('thread'), sel = getSelection();
                const path = node => {
                    const indices = [];
                    for (; node && node !== root; node = node.parentNode) {
                        if (!node.parentNode) return null;
                        indices.unshift(Array.prototype.indexOf.call(node.parentNode.childNodes, node));
                    }
                    return node ? indices : null;
                };
                const first = [...root.children].find(e => e.getBoundingClientRect().bottom > 0);
                const ring = document.querySelector('.target[id^="entry-"],#gap.target');
                return {
                    end: window.__ymuxPin ? window.__ymuxPin.end
                        : innerHeight + scrollY >= document.documentElement.scrollHeight - 2,
                    y: scrollY, anchor: first ? first.id : null, top: first ? first.getBoundingClientRect().top : 0,
                    details: [...root.querySelectorAll('details')].map(d => d.open),
                    checked: [...root.querySelectorAll('input')].map(i => i.checked),
                    ring: ring ? [ring.id, ring.classList.contains('reveal-target')] : null,
                    selection: sel.rangeCount && !sel.isCollapsed
                        ? [path(sel.anchorNode), sel.anchorOffset, path(sel.focusNode), sel.focusOffset] : null
                };
            })()
            """

        /// Puts `state` back into the spare's page; places the view again after the images on
        /// screen have loaded, since images above the first block would move it.
        private static let restore = """
            const root = document.getElementById('thread');
            root.querySelectorAll('details').forEach((d, i) => { if (i < state.details.length) d.open = state.details[i]; });
            root.querySelectorAll('input').forEach((input, i) => { if (i < state.checked.length) input.checked = state.checked[i]; });
            root.querySelectorAll('[data-choice-goal]').forEach(group => {
                const send = group.querySelector('button.choice-send');
                if (send) send.disabled = !group.querySelector('input.choice-option:checked');
            });
            const sel = getSelection();
            sel.removeAllRanges();
            if (state.selection) {
                const [a, x, b, y] = state.selection, node = path => path.reduce((n, i) => n && n.childNodes[i], root);
                if (a && b) try { sel.setBaseAndExtent(node(a), x, node(b), y); } catch {}
            }
            window.__ymuxPin.end = state.end;
            const place = () => {
                if (state.end) return scrollTo(0, document.documentElement.scrollHeight);
                const first = state.anchor && document.getElementById(state.anchor);
                if (first) scrollBy(0, first.getBoundingClientRect().top - state.top); else scrollTo(0, state.y);
            };
            place();
            await (async () => { \(DiscussionPatch.imagesReadyScript(limit: 120)) })();
            place();
            """
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}
