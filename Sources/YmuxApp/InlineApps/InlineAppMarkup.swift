import Foundation
import YmuxCore
import YmuxProtocol
import YmuxInlineApps

/// A saved app becomes a button in the discussion. Its HTML runs only in the panel.
enum InlineAppMarkup {
    static func body(_ entry: GoalLedgerEntry, surface: InlineApp.Surface) -> String {
        guard InlineApp.entryShowsApps(authorID: entry.authorID, kind: entry.kind), entry.deletedAt == nil, InlineApp.mayContainBlock(entry.body) else { return LedgerMarkdown.render(entry.body) }
        let segments = InlineApp.segments(entry.body)
        guard segments.contains(where: { if case .app = $0 { true } else { false } }) else { return LedgerMarkdown.render(entry.body) }
        return segments.map { segment in
            switch segment {
            case .markdown(let text): return LedgerMarkdown.render(text)
            case .app(let index, let block): return button(InlineApp.Ref(surface: surface, entryID: entry.id, index: index), block: block, surface: surface)
            }
        }.joined()
    }

    /// The apps of `entries` that have a snapshot, by `Ref.key`, for the panel.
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

    private static func button(_ ref: InlineApp.Ref, block: InlineApp.Block?, surface: InlineApp.Surface) -> String {
        guard let block else {
            return "<div class=\"app-note\">This app block isn't valid JSON, so ymux can't show it.</div>"
        }
        let title = LedgerMarkdown.escape(block.displayTitle)
        guard let snapshot = block.snapshot, InlineApp.snapshot(snapshot, belongsTo: surface) else {
            let reason = LedgerMarkdown.escape(block.error ?? "ymux didn't save a copy of it")
            return "<div class=\"app-note\"><strong>\(title)</strong> isn't available: \(reason)</div>"
        }
        return """
        <button type="button" class="app-button" data-app="\(LedgerMarkdown.escape(ref.key))" data-snapshot="\(LedgerMarkdown.escape(snapshot))">
          <svg aria-hidden="true" width="18" height="18" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.5">
            <rect x="2" y="3" width="16" height="14" rx="3"/><path d="M12 3v14"/>
          </svg>
          <span class="app-title">\(title)</span>
          <span class="app-open">Open in Panel</span><span class="app-active">Showing in Panel</span>
        </button>
        """
    }

    static let css = """
    .app-button{display:flex;align-items:center;gap:9px;width:100%;box-sizing:border-box;appearance:none;margin:10px 0;padding:10px 12px;border:1px solid var(--line);border-radius:9px;background:var(--raised);font:inherit;font-size:.92rem;color:var(--link,var(--accent));text-align:left;cursor:pointer}
    .app-button svg{flex:none}
    .app-title{flex:1;min-width:0;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;font-weight:600;color:var(--text)}
    .app-open,.app-active{font-size:.85rem;font-weight:500}
    .app-button:hover,.app-button[aria-current]{border-color:currentColor;background:color-mix(in srgb,currentColor 8%,var(--raised))}
    .app-button:focus-visible{outline:2px solid currentColor;outline-offset:2px}
    .app-button:not([aria-current]) .app-active,.app-button[aria-current] .app-open{display:none}
    .app-note{margin:10px 0;padding:8px 12px;border:1px dashed var(--line);border-radius:8px;color:var(--muted);font-size:.923rem}.app-note strong{color:var(--text)}
    """

    /// Delegation survives message patches. Only the host can choose the active app, and
    /// the label lives outside the cached message HTML so a click leaves selection intact.
    static let buttonScript = """
    (() => {
      document.addEventListener('click', event => {
        const button = event.target.closest('button[data-app]');
        if (button) window.webkit.messageHandlers.ymuxOpenApp.postMessage([button.dataset.app, button.dataset.snapshot]);
      });
      let active;
      function mark() {
        for (const button of document.querySelectorAll('button[data-app]')) {
          if (button.dataset.app === active) button.setAttribute('aria-current','true');
          else button.removeAttribute('aria-current');
        }
      }
      const patches = new MutationObserver(mark);
      window.ymuxShowingApp = key => {
        active = key;
        patches.disconnect();
        if (key) patches.observe(document.body, {childList:true, subtree:true});
        mark();
      };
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
