import WebKit
import YmuxCore

/// Updates a rendered review in the same document. Reusing the connected
/// textarea and its ancestors lets WebKit keep the editing session.
@MainActor public enum ReviewPagePatch {
    public static func install(in controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: composition, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }

    public static func apply(_ html: String, options: [String: Any], find: String? = nil, to view: WKWebView,
                             completion: @escaping (Result<Any, Error>) -> Void) {
        let search = find.map { "return " + $0 } ?? "return null"
        let body = """
        return await (async (restore, reveal, find) => {
        \(patch)
        })((s) => { \(ReviewPage.restoreBody) }, (s) => { \(ReviewPage.revealBody) }, () => { \(search) });
        """
        // The browser parses the generated HTML in an inert template. It remains
        // data even when it contains markup or JavaScript syntax.
        view.callAsyncJavaScript(body, arguments: ["html": html, "options": options], in: nil, in: .page, completionHandler: completion)
    }

    private static let composition = #"""
    document.addEventListener('compositionstart', event => {
        window.__ymuxReviewComposing = event.target;
    }, true);
    document.addEventListener('compositionend', () => {
        window.__ymuxReviewComposing = null;
    }, true);
    """#

    private static let patch = #"""
    const template = document.createElement('template');
    template.innerHTML = html;
    const incoming = template.content.querySelector('main#review');
    const main = document.getElementById('review');
    const style = template.content.querySelector('style');
    if (!incoming || !main || !style) throw new Error('Invalid review page');
    // Keep the original head and CSP. Remove scripts and inline handlers
    // from incoming nodes, including handlers an app-evaluated click could call.
    incoming.querySelectorAll('script').forEach(script => script.remove());
    for (const node of incoming.querySelectorAll('*')) {
        for (const name of node.getAttributeNames()) {
            if (name.toLowerCase().startsWith('on')) node.removeAttribute(name);
        }
    }

    const active = document.activeElement;
    const drafts = [...main.querySelectorAll('textarea[id^="draft-"]')];
    const editor = active?.closest('textarea[id^="draft-"]');
    const scroll = {x: scrollX, y: scrollY};
    function codeRow(anchor) {
        if (!anchor) return null;
        const section = document.getElementById(anchor.file);
        const attribute = anchor.side === 'o' ? 'data-o' : 'data-n';
        const selector = 'table.diff tr.r[' + attribute + '="' + CSS.escape(anchor.line) + '"]';
        return section?.querySelector(selector);
    }

    // Keys identify review pieces among their siblings. Diff rows need both
    // sides for split view. A composer or thread inside a table has an extra
    // row/cell wrapper, which must stay connected with it.
    function key(node) {
        if (node.nodeType !== Node.ELEMENT_NODE) return '';
        if (node.id) return 'id:' + node.id;
        if (node.matches('tr.r')) return 'line:' + JSON.stringify([node.dataset.p, node.dataset.x, node.dataset.o, node.dataset.n]);
        if (node.matches('tr.threadrow, tr.inline-edit')) return 'box:' + node.firstElementChild?.firstElementChild?.id;
        if (node.matches('div.tr') && node.firstElementChild?.id) return 'box:' + node.firstElementChild.id;
        if (node.matches('img, video')) return 'media:' + node.getAttribute('src');
        return '';
    }

    function match(parent, fresh) {
        const groups = new Map();
        function signature(node) {
            return key(node) || 'type:' + node.nodeName + ':' + (node.classList?.[0] || '');
        }
        for (const node of parent.childNodes) {
            const sig = signature(node);
            if (!groups.has(sig)) groups.set(sig, []);
            groups.get(sig).push(node);
        }
        const positions = new Map();
        return [...fresh.childNodes].map(next => {
            const sig = signature(next);
            const index = positions.get(sig) || 0;
            positions.set(sig, index + 1);
            const node = groups.get(sig)?.[index];
            return {node: node?.nodeName === next.nodeName ? node : null, next};
        });
    }

    // In the common case an incoming reply can be patched while a composition
    // continues. Wait only when this update would discard or disable the box.
    function keepsEditor(parent, fresh, editor) {
        if (parent === editor) return !fresh.readOnly;
        const pair = match(parent, fresh).find(({node}) => node?.contains(editor));
        return !!pair && keepsEditor(pair.node, pair.next, editor);
    }
    const composing = window.__ymuxReviewComposing;
    if (composing && main.contains(composing) &&
        (!keepsEditor(main, incoming, composing) || (options.focus && 'draft-' + options.focus !== composing.id))) {
        await new Promise(resolve => {
            function done() {
                document.removeEventListener('compositionend', done, true);
                composing.removeEventListener('blur', done, true);
                if (window.__ymuxReviewComposing === composing) window.__ymuxReviewComposing = null;
                setTimeout(resolve, 0);
            }
            document.addEventListener('compositionend', done, true);
            composing.addEventListener('blur', done, true);
        });
        // The app may have newer content by the time the composition ends.
        return {retry: true};
    }

    function visibleAnchors() {
        if (!scroll.y) return [];
        const seen = new Set();
        const anchors = [];
        for (const y of [2, 40, 80, 160, innerHeight / 2, innerHeight * 0.8]) {
            if (y >= innerHeight) continue;
            for (const x of [20, innerWidth / 3, innerWidth / 2]) {
                const hit = document.elementFromPoint(x, y);
                if (!hit || hit.closest('.fh')) continue;
                const node = hit.closest('tr.r, p, li, pre, summary, h1, h2, h3, h4, .msg, .thread, .composer, .foldnote, figure');
                if (!node || !main.contains(node) || seen.has(node)) continue;
                seen.add(node);
                const file = node.matches('tr.r') && node.closest('section.file');
                const side = node.dataset.n ? 'n' : 'o';
                const line = node.dataset[side];
                const code = file && line ? {file: file.id, side, line} : null;
                anchors.push({node, top: node.getBoundingClientRect().top, code});
            }
        }
        return anchors;
    }
    const anchors = visibleAnchors();
    const selection = editor && {
        start: editor.selectionStart, end: editor.selectionEnd, direction: editor.selectionDirection,
        x: editor.scrollLeft, y: editor.scrollTop
    };

    // Updating a saved paragraph can turn an inline code span into a link.
    // Keep its text selection even if WebKit had to replace an endpoint node.
    function textPosition(node, offset) {
        const element = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
        const block = element?.closest('p, li, h1, h2, h3, h4, td.cd, pre');
        if (!block || !main.contains(block)) return null;
        const prefix = new Range();
        prefix.setStart(block, 0);
        prefix.setEnd(node, offset);
        return {block, offset: prefix.toString().length};
    }
    function textEndpoint(position) {
        if (!position?.block.isConnected) return null;
        const walker = document.createTreeWalker(position.block, NodeFilter.SHOW_TEXT);
        let offset = position.offset;
        while (walker.nextNode()) {
            const node = walker.currentNode;
            if (offset <= node.length) return [node, offset];
            offset -= node.length;
        }
        return null;
    }
    const pageSelection = !editor && window.getSelection();
    const selectedRange = pageSelection && !pageSelection.isCollapsed ? pageSelection.getRangeAt(0) : null;
    const selectedText = selectedRange?.toString();
    const selectedStart = selectedRange && textPosition(selectedRange.startContainer, selectedRange.startOffset);
    const selectedEnd = selectedRange && textPosition(selectedRange.endContainer, selectedRange.endOffset);
    const backwards = selectedRange && (pageSelection.anchorNode !== selectedRange.startContainer || pageSelection.anchorOffset !== selectedRange.startOffset);

    function attributes(node, next) {
        const current = node.classList.contains('cur');
        const keep = name => (name === 'open' && node.tagName === 'DETAILS')
            || (name === 'hidden' && node.classList.contains('ca'));
        for (const name of node.getAttributeNames()) {
            if (!keep(name) && !next.hasAttribute(name)) node.removeAttribute(name);
        }
        for (const {name, value} of next.attributes) {
            const wanted = name === 'class' && current ? value + ' cur' : value;
            if (!keep(name) && node.getAttribute(name) !== wanted) node.setAttribute(name, wanted);
        }
    }

    function reconcile(parent, fresh) {
        if (parent.isEqualNode(fresh)) return;
        const pairs = match(parent, fresh);
        const kept = new Set(pairs.map(({node}) => node));
        for (const node of [...parent.childNodes]) {
            if (!kept.has(node)) node.remove();
        }
        let after = null;
        for (let i = pairs.length - 1; i >= 0; --i) {
            const {node, next} = pairs[i];
            if (!node) {
                const inserted = document.importNode(next, true);
                parent.insertBefore(inserted, after);
                after = inserted;
            } else {
                // Work around the focused branch. Even moving the same node
                // with insertBefore would blur a textarea inside it.
                if (node.nextSibling !== after && !node.contains(active)) parent.insertBefore(node, after);
                if (node.nodeType === Node.ELEMENT_NODE) {
                    attributes(node, next);
                    if (node.tagName !== 'TEXTAREA') reconcile(node, next);
                } else if (node.nodeValue !== next.nodeValue) node.nodeValue = next.nodeValue;
                after = node;
            }
        }
    }

    window.__ymuxReviewResize?.disconnect();
    const sheet = document.head.querySelector('style');
    if (sheet.textContent !== style.textContent) sheet.textContent = style.textContent;
    reconcile(main, incoming);
    for (const draft of drafts) {
        if (draft.isConnected) continue;
        const next = document.getElementById(draft.id);
        if (next && !next.readOnly) next.value = draft.value;
    }
    const nav = window.__ymuxNav;
    if (nav) for (const node of main.querySelectorAll('[data-nav]')) {
        if (node.dataset.nav === nav && !node.classList.contains('cur')) node.classList.add('cur');
    }

    const gap = codeRow(options.gapAnchor);
    let place = gap ? {node: gap, top: options.gapAnchor.top} : null;
    if (!place) for (const {node, top, code} of anchors) {
        const kept = node.isConnected ? node : codeRow(code);
        if (kept?.getClientRects().length) { place = {node: kept, top}; break; }
    }
    const delta = place ? place.node.getBoundingClientRect().top - place.top : scroll.y - scrollY;
    const top = scrollY + delta;
    if (Math.abs(top - scrollY) >= 0.5 || scroll.x !== scrollX) scrollTo(scroll.x, top);
    if (selection && !editor.isConnected && !options.focus) {
        const next = document.getElementById(editor.id);
        if (next) {
            next.focus({preventScroll: true});
            next.setSelectionRange(selection.start, selection.end, selection.direction);
            next.scrollLeft = selection.x;
            next.scrollTop = selection.y;
        }
    }
    if (selectedText && (!pageSelection.rangeCount || pageSelection.getRangeAt(0).toString() !== selectedText)) {
        const start = textEndpoint(selectedStart);
        const end = textEndpoint(selectedEnd);
        if (start && end) {
            const next = new Range();
            next.setStart(...start);
            next.setEnd(...end);
            if (next.toString() === selectedText) pageSelection.setBaseAndExtent(...(backwards ? end : start), ...(backwards ? start : end));
        }
    }
    const revealed = options.reveal ? reveal(options.reveal) : null;
    const matches = find();
    if (options.focus && !composing) restore({focus: options.focus});

    // Media newly inserted above the anchor can change its height after this
    // script returns. Continue anchoring until it loads or the reader moves.
    // Newer WebKit versions may already compensate for this resize.
    if (place && !options.focus && !options.reveal && !options.revealFind) {
        const {node} = place;
        const loading = media => media.isConnected && (media.tagName === 'IMG' ? !media.complete : !media.readyState && !media.error);
        const pending = [...main.querySelectorAll('img, video')].filter(media =>
            loading(media) && (media.compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING));
        if (pending.length) {
            let y = scrollY;
            const top = node.getBoundingClientRect().top;
            const observer = new ResizeObserver(() => {
                if (!node.isConnected || Math.abs(scrollY - y) >= 1) { observer.disconnect(); return; }
                const shift = node.getBoundingClientRect().top - top;
                if (Math.abs(shift) >= 0.5) scrollBy(0, shift);
                y = scrollY;
                if (!pending.some(loading)) observer.disconnect();
            });
            window.__ymuxReviewResize = observer;
            observer.observe(main);
        }
    }
    return {revealed, matches};
    """#
}
