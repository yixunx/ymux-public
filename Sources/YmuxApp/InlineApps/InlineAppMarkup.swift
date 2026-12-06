import Foundation
import YmuxCore
import YmuxProtocol
import YmuxInlineApps

/// How a discussion page shows an entry's `ymux-app` blocks (#356). The page itself never runs
/// them: each app with a snapshot becomes a slot of the app's height (`data-app`), and the
/// discussion's overlay (`InlineAppOverlay`) puts the app's own sandboxed view over the slot.
/// A block without a snapshot shows why. Only a saved agent entry has apps: a user's reply, a
/// deleted entry or an edit preview renders its blocks as code.
enum InlineAppMarkup {
    /// The slot's header, which the overlay draws, above the app.
    static let headerHeight = 34

    /// The entry's body HTML, with its apps' slots.
    static func body(_ entry: GoalLedgerEntry, surface: InlineApp.Surface) -> String {
        guard InlineApp.entryShowsApps(authorID: entry.authorID, kind: entry.kind), entry.deletedAt == nil, InlineApp.mayContainBlock(entry.body) else { return LedgerMarkdown.render(entry.body) }
        let segments = InlineApp.segments(entry.body)
        guard segments.contains(where: { if case .app = $0 { true } else { false } }) else { return LedgerMarkdown.render(entry.body) }
        return segments.map { segment in
            switch segment {
            case .markdown(let text): return LedgerMarkdown.render(text)
            case .app(let index, let block): return slot(InlineApp.Ref(surface: surface, entryID: entry.id, index: index), block: block, surface: surface)
            }
        }.joined()
    }

    /// The apps of `entries` that have a snapshot, by `Ref.key`, for the overlay.
    static func apps(_ entries: [GoalLedgerEntry], surface: InlineApp.Surface) -> [String: (ref: InlineApp.Ref, block: InlineApp.Block)] {
        var result: [String: (ref: InlineApp.Ref, block: InlineApp.Block)] = [:]
        for entry in entries where InlineApp.entryShowsApps(authorID: entry.authorID, kind: entry.kind) && entry.deletedAt == nil && InlineApp.mayContainBlock(entry.body) {
            for fence in InlineApp.fences(in: entry.body) {
                guard let block = fence.block, let snapshot = block.snapshot, InlineApp.snapshot(snapshot, belongsTo: surface) else { continue }
                let ref = InlineApp.Ref(surface: surface, entryID: entry.id, index: fence.index)
                result[ref.key] = (ref, block)
            }
        }
        return result
    }

    private static func slot(_ ref: InlineApp.Ref, block: InlineApp.Block?, surface: InlineApp.Surface) -> String {
        guard let block else {
            return "<div class=\"app-note\">This app block isn't valid JSON, so ymux can't show it.</div>"
        }
        let title = LedgerMarkdown.escape(block.displayTitle)
        guard let snapshot = block.snapshot, InlineApp.snapshot(snapshot, belongsTo: surface) else {
            let reason = LedgerMarkdown.escape(block.error ?? "ymux didn't save a copy of it")
            return "<div class=\"app-note\"><strong>\(title)</strong> isn't available: \(reason)</div>"
        }
        // The snapshot is part of the markup, so a reload (a new snapshot) patches the slot.
        return "<div class=\"app-slot\" data-app=\"\(LedgerMarkdown.escape(ref.key))\" data-snapshot=\"\(LedgerMarkdown.escape(snapshot))\" style=\"height:\(block.displayHeight + headerHeight)px\">"
            + "<div class=\"app-fallback\"><strong>\(title)</strong><span>Interactive app</span></div></div>"
    }

    static let css = """
    .app-slot{position:relative;margin:10px 0;border:1px solid var(--line);border-radius:8px;background:var(--raised);overflow:hidden}
    .app-fallback{display:flex;gap:8px;align-items:baseline;padding:8px 12px;color:var(--muted);font-size:.923rem}.app-fallback strong{color:var(--text);font-weight:600}
    .app-note{margin:10px 0;padding:8px 12px;border:1px dashed var(--line);border-radius:8px;color:var(--muted);font-size:.923rem}.app-note strong{color:var(--text)}
    """

    /// Reports where the page's slots are, in the view's coordinates, whenever that may have
    /// changed: scrolling, resizing, patches. It runs in a world of its own; the page's own
    /// JavaScript stays off.
    static let slotScript = """
    (() => {
      let pending = false, last = -1;
      const report = () => {
        pending = false;
        const slots = [...document.querySelectorAll('[data-app]')].map(e => { const r = e.getBoundingClientRect(); return { key: e.dataset.app, snapshot: e.dataset.snapshot || '', x: r.left, y: r.top, w: r.width, h: r.height }; });
        if (!slots.length && last === 0) return;
        last = slots.length;
        window.webkit.messageHandlers.ymuxAppSlots.postMessage({ slots, w: window.innerWidth, h: window.innerHeight });
      };
      const later = () => { if (!pending) { pending = true; requestAnimationFrame(report); } };
      window.addEventListener('scroll', report, { passive: true, capture: true });
      window.addEventListener('resize', later);
      new MutationObserver(later).observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style'] });
      if (window.ResizeObserver) new ResizeObserver(later).observe(document.documentElement);
      Object.defineProperty(window, '__ymuxReportAppSlots', { value: () => { last = -1; report(); } });
      later();
    })();
    """
}

extension InlineAppTheme {
    /// The discussion's colors and text size, so an app looks like the page around it.
    init(_ theme: WorkspaceTheme, fontSize: Double) {
        self.init(dark: !theme.isLightAppearance, background: "#" + theme.background, text: "#" + theme.color(.text), secondaryText: "#" + theme.color(.secondaryText),
                  accent: "#" + theme.accent, border: "#" + theme.color(.border), fontSize: Settings.textSize(fontSize, default: 15) * 0.93)
    }
}
