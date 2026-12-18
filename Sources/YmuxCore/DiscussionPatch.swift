import Foundation

/// Incremental updates for a rendered discussion (#121). The page is a list of
/// top-level blocks, each one element with a unique `id`. Instead of reloading
/// the whole document, the app sends a patch that removes, replaces and inserts
/// blocks, then reads back the block IDs to confirm the page matches.
public enum DiscussionPatch {
    public struct Block: Equatable {
        public let id: String
        public let html: String
        public init(id: String, html: String) { self.id = id; self.html = html }
    }

    public enum Operation: Equatable {
        case remove(String)
        case replace(String, String)
        /// Insert before the block with this ID, or at the end when nil.
        case insert(before: String?, String)
    }

    /// The operations with their HTML as the page should have it (goal chips filled in, #478).
    public static func map(_ operations: [Operation], _ html: (String) -> String) -> [Operation] {
        operations.map {
            switch $0 {
            case .remove: $0
            case .replace(let id, let block): .replace(id, html(block))
            case .insert(let before, let block): .insert(before: before, html(block))
            }
        }
    }

    /// The operations that turn `old` into `new`, or nil when a full reload is
    /// simpler or safer: duplicate IDs, or blocks that kept their place but
    /// changed order.
    public static func operations(from old: [Block], to new: [Block]) -> [Operation]? {
        let oldIDs = old.map(\.id), newIDs = new.map(\.id)
        guard Set(oldIDs).count == oldIDs.count, Set(newIDs).count == newIDs.count else { return nil }
        let kept = Set(newIDs)
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0.html) })
        let survivors = oldIDs.filter { kept.contains($0) }
        guard survivors == newIDs.filter({ previous[$0] != nil }) else { return nil }
        var operations = oldIDs.filter { !kept.contains($0) }.map(Operation.remove)
        // Each new block goes before the next surviving block that follows it.
        var anchor: String?
        var inserts: [Operation] = []
        for block in new.reversed() {
            if let html = previous[block.id] {
                if html != block.html { operations.append(.replace(block.id, block.html)) }
                anchor = block.id
            } else { inserts.append(.insert(before: anchor, block.html)) }
        }
        return operations + inserts.reversed()
    }

    /// Applies operations to a block list the way the page script does; used to
    /// check patches in tests. Returns nil when an operation names a missing block.
    public static func apply(_ operations: [Operation], to blocks: [Block], id: (String) -> String?) -> [Block]? {
        var blocks = blocks
        for operation in operations {
            switch operation {
            case .remove(let target):
                guard let i = blocks.firstIndex(where: { $0.id == target }) else { return nil }
                blocks.remove(at: i)
            case .replace(let target, let html):
                guard let i = blocks.firstIndex(where: { $0.id == target }), let newID = id(html), newID == target else { return nil }
                blocks[i] = Block(id: target, html: html)
            case .insert(let before, let html):
                guard let newID = id(html) else { return nil }
                let block = Block(id: newID, html: html)
                if let before {
                    guard let i = blocks.firstIndex(where: { $0.id == before }) else { return nil }
                    blocks.insert(block, at: i)
                } else { blocks.append(block) }
            }
        }
        return blocks
    }

    /// An app-evaluated script (page JavaScript stays disabled) that applies the
    /// operations inside `container`, keeps the reader pinned to the newest
    /// message when they were near the bottom (or `reveal` is set). An incoming
    /// message may open at its start if taller than the viewport. Returns the
    /// resulting block IDs, or null if the patch needs to be replaced by a reload.
    public static func script(_ operations: [Operation], container: String, reveal: Bool, keeping entryID: String? = nil,
                              incoming: String? = nil, expansion: (next: String, top: Double)? = nil) -> String {
        let encoded = operations.map { operation -> [String?] in
            switch operation {
            case .remove(let id): return ["r", id, nil]
            case .replace(let id, let html): return ["s", id, html]
            case .insert(let before, let html): return ["i", before, html]
            }
        }
        let json = String(data: (try? JSONSerialization.data(withJSONObject: encoded.map { $0.map { $0 as Any? ?? NSNull() } })) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        let box = String(data: (try? JSONEncoder().encode(container)) ?? Data(), encoding: .utf8) ?? "\"\""
        let follow = incoming.map { latestScript(startOf: $0) } ?? "window.scrollTo(0,document.body.scrollHeight)"
        let restore = expansion.map { restoreExpansionScript(next: $0.next, top: $0.top) }
            ?? "if(near||\(reveal)){\(follow)}"
        return """
        (()=>{const box=document.getElementById(\(box));if(!box)return null;
        const anchor=\(Self.json(entryID));
        const top=anchor&&document.getElementById(anchor)?.getBoundingClientRect().top;
        const near=window.innerHeight+window.scrollY>=document.body.scrollHeight-100;
        const make=h=>{const t=document.createElement('template');t.innerHTML=h;return t.content.firstElementChild};
        for(const [op,id,html] of \(json)){
        if(op==='r'){const e=document.getElementById(id);if(!e||e.parentNode!==box)return null;e.remove()}
        else if(op==='s'){
            const e=document.getElementById(id),n=make(html);
            if(!e||!n||e.parentNode!==box)return null;
            for(const name of ['target','reveal-target','reveal-fading'])if(e.classList.contains(name))n.classList.add(name);
            e.replaceWith(n)
        }
        else{const n=make(html);if(!n)return null;if(id===null){box.appendChild(n)}else{const e=document.getElementById(id);if(!e||e.parentNode!==box)return null;box.insertBefore(n,e)}}}
        if(anchor){
            if(window.__ymuxPin)window.__ymuxPin.end=false;
            const next=document.getElementById(anchor)?.getBoundingClientRect().top;
            if(Number.isFinite(top)&&Number.isFinite(next)){
                window.scrollBy(0,next-top);
                \(choiceViewportAnchor)
            }
        }else{\(restore)}
        return Array.from(box.children).map(e=>e.id)})()
        """
    }

    /// Prepares the WebKit resize handler before AppKit finishes the panel's layout. The
    /// height increase usually comes entirely from the top; AppKit confirms the actual rise.
    private static let choiceViewportAnchor = """
    window.__ymuxChoiceAnchor?.cancel();
    const height=window.innerHeight,width=window.innerWidth;
    const padding=()=>parseFloat(box.style.paddingTop)||0;
    const keep=(rise)=>{
        const now=document.getElementById(anchor)?.getBoundingClientRect().top;
        if(!Number.isFinite(now))return;
        const y=window.scrollY+now-top-rise;
        if(y<0){
            // WebKit cannot scroll above zero. Keep the difference as space until the
            // reader scrolls past it, then remove it without moving the visible content.
            box.style.paddingTop=(padding()-y)+'px';
            if(!window.__ymuxViewportPadding){
                window.__ymuxViewportPadding=true;
                window.addEventListener('scroll',()=>{
                    const pad=padding(),scroll=window.scrollY;
                    if(pad>0&&scroll>=pad){
                        box.style.removeProperty('padding-top');
                        window.scrollTo(0,scroll-pad)
                    }
                },{passive:true})
            }
        }
        if(window.__ymuxPin)window.__ymuxPin.end=false;
        window.scrollTo(0,Math.max(0,y));
    };
    const resize=()=>{if(window.innerWidth===width)keep(Math.max(0,window.innerHeight-height))};
    const cancel=()=>window.removeEventListener('resize',resize);
    window.addEventListener('resize',resize,{once:true});
    window.__ymuxChoiceAnchor={id:anchor,keep,cancel};
    """

    public static func compensateViewportRise(_ amount: Double, keeping entryID: String) -> String {
        """
        (()=>{const anchor=window.__ymuxChoiceAnchor;
        if(anchor?.id!==\(json(entryID)))return;
        anchor.cancel();
        anchor.keep(\(amount));
        delete window.__ymuxChoiceAnchor})()
        """
    }

    /// The current ring lives in the document. Replacing a block copies its live
    /// classes, while switching documents or clearing the ring starts afresh.
    private static let highlightHelpers = #"""
    const clearHighlight=(onlyReveal=false)=>{
        const e=document.querySelector('.target[id^="entry-"],#gap.target');
        if(onlyReveal&&!e?.classList.contains('reveal-target'))return;
        clearTimeout(window.__ymuxRevealTimer);
        e?.classList.remove('target','reveal-target','reveal-fading');
    };
    const highlight=(e,transient)=>{
        clearHighlight();
        e.classList.add('target');
        if(transient){
            e.classList.add('reveal-target');
            window.__ymuxRevealTimer=setTimeout(()=>{
                document.querySelector('.reveal-target')?.classList.add('reveal-fading');
                window.__ymuxRevealTimer=setTimeout(()=>clearHighlight(true),200);
            },2800);
        }
    };
    """#

    public static func clearHighlightScript(onlyReveal: Bool = false) -> String {
        "(()=>{\(highlightHelpers)clearHighlight(\(onlyReveal))})()"
    }

    public static func revealScript(_ entryID: String, highlight: Bool) -> String {
        """
        (()=>{const e=document.getElementById(\(json("entry-" + entryID)));if(!e)return;
        \(highlightHelpers)
        if(\(highlight))highlight(e,true);else clearHighlight();
        e.scrollIntoView({block:'start'})})()
        """
    }

    /// Step from an on-screen ring, or from the top of the viewport. A step at
    /// the end still adopts the highlighted message for keyboard navigation.
    public static func stepScript(_ step: Int) -> String {
        #"""
        (()=>{
            const entries=[...document.querySelectorAll('[id^="entry-"],#gap')];
            if(!entries.length)return null;
            \#(highlightHelpers)
            const forward=\#(step)>0,top=e=>e.getBoundingClientRect().top;
            let current=entries.findIndex(e=>e.classList.contains('target')),next=-1;
            if(current>=0){
                const rect=entries[current].getBoundingClientRect();
                if(rect.bottom<=0||rect.top>=window.innerHeight)current=-1;
            }
            if(current>=0)next=Math.max(0,Math.min(entries.length-1,current+(forward?1:-1)));
            else if(forward){
                next=entries.findIndex(e=>top(e)>8);
                if(next<0)next=entries.length-1;
            }else entries.forEach((entry,index)=>{if(top(entry)<-8)next=index});
            if(next<0)return null;
            highlight(entries[next],false);
            if(next!==current)entries[next].scrollIntoView({block:'start'});
            return entries[next].id
        })()
        """#
    }

    /// Keep the post below Show earlier at its old viewport offset, in the patch itself
    /// or after a full reload. WebKit may have already absorbed some or all of the shift.
    public static func restoreExpansionScript(next: String, top: Double) -> String {
        """
        (()=>{const post=document.getElementById(\(json(next)));
        if(!post)return;
        if(window.__ymuxPin)window.__ymuxPin.end=false;
        window.scrollBy(0,post.getBoundingClientRect().top - \(top))})();
        """
    }

    /// Continue stepping from the newest of the newly expanded messages (#174).
    public static func highlightAfterExpandScript(next: String) -> String {
        """
        (()=>{const n=\(json(next))?document.getElementById(\(json(next))):null;
        const t=n?.previousElementSibling||document.getElementById('gap')||[...document.querySelectorAll('[id^=entry-]')].pop();
        if(!t)return null;
        \(highlightHelpers)
        highlight(t,false);
        const rect=t.getBoundingClientRect();
        // If the gap was scrolled offscreen, reveal just the nearest line, even on a tall post.
        const line=Math.min(rect.height,parseFloat(getComputedStyle(t).lineHeight)||20);
        if(rect.bottom<=0)window.scrollBy(0,rect.bottom-line);
        else if(rect.top>=window.innerHeight)window.scrollBy(0,rect.top-window.innerHeight+line);
        return t.id})()
        """
    }

    private static func json(_ value: String?) -> String {
        guard let value else { return "null" }
        return String(data: (try? JSONEncoder().encode(value)) ?? Data(), encoding: .utf8) ?? "null"
    }

    /// A click in the gutter or between blocks can release the native layout
    /// as soon as mouseUp has been delivered. Over text we keep the platform's
    /// double-click interval so a second press can select a word at the same point.
    public static func blankClickScript(x: Double, y: Double) -> String {
        """
        (()=>{const x=\(x),y=\(y),hit=document.elementFromPoint(x,y);
        if(!hit||hit.closest('a,button,summary,img,input,textarea,select'))return false;
        const caret=document.caretRangeFromPoint(x,y),text=caret?.startContainer;
        if(text?.nodeType!==Node.TEXT_NODE)return true;
        const range=document.createRange();range.selectNodeContents(text);
        return !Array.from(range.getClientRects()).some(r=>x>=r.left&&x<=r.right&&y>=r.top&&y<=r.bottom)})()
        """
    }

    /// Installs, once per document, what keeps a discussion at its end (#270): while the view is
    /// at the end (as of its last scroll), a resize (the panels above changing height on a goal
    /// switch, the window) or an image finishing loading scrolls it back to the end. Scrolling
    /// away (a reader, ←/→, a search) stops it until the view is at the end again.
    public static let pinScript = """
    if(!window.__ymuxPin){const p=window.__ymuxPin={end:false};
    const end=()=>window.innerHeight+window.scrollY>=document.documentElement.scrollHeight-2;
    window.addEventListener('scroll',()=>{p.end=end()},{passive:true});
    const keep=()=>{if(p.end)window.scrollTo(0,document.documentElement.scrollHeight)};
    window.addEventListener('resize',keep);document.addEventListener('load',ev=>{if(ev.target.tagName==='IMG')keep()},true)}
    """

    /// A reader following a new reply needs its start when the whole reply cannot fit.
    /// The ID includes the rendered block's `entry-` prefix.
    public static func latestScript(startOf blockID: String? = nil) -> String {
        """
        \(pinScript)
        (()=>{const reply=document.getElementById(\(json(blockID)));
        if(reply&&reply.getBoundingClientRect().height>window.innerHeight){
            window.__ymuxPin.end=false;
            reply.scrollIntoView({block:'start'});
        }else{
            window.scrollTo(0,document.documentElement.scrollHeight);
            window.__ymuxPin.end=true;
        }})()
        """
    }

    /// For `callAsyncJavaScript` after `replaceScript` in a hidden view (#270): waits, at most
    /// `limit` milliseconds, for the images on screen or near it to load (they're lazy, so only
    /// those load now; one in the newest post would shift the page as it arrives), then puts a
    /// view that was at the end back at the end, so the page is final before it's shown.
    public static func imagesReadyScript(limit: Int) -> String {
        """
        const h=window.innerHeight,near=[...document.images].filter(i=>{const r=i.getBoundingClientRect();return !i.complete&&r.bottom>-200&&r.top<h+200});
        if(near.length)await Promise.race([Promise.all(near.map(i=>new Promise(r=>{i.addEventListener('load',r,{once:true});i.addEventListener('error',r,{once:true})}))),new Promise(r=>setTimeout(r,\(limit)))]);
        if(window.__ymuxPin&&window.__ymuxPin.end)window.scrollTo(0,document.documentElement.scrollHeight);
        return near.length
        """
    }

    /// An app-evaluated script that shows another page in the same document (#270): it replaces
    /// everything inside `container` with `blocks` and, in the same task, puts the view where
    /// that page opens: on `anchor` when it's given and present, else at the end (`bottom`) or
    /// the top. The next frame WebKit paints is the new page in place, with no load, no blank
    /// and no first paint at the top; images that arrive later keep it at the end (`pinScript`).
    /// Returns the block IDs, or null when the container is missing.
    public static func replaceScript(_ blocks: [Block], container: String, anchor: String?, bottom: Bool, highlight: Bool = true) -> String {
        return """
        (()=>{const box=document.getElementById(\(json(container)));if(!box)return null;
        \(pinScript)
        \(highlightHelpers)
        clearHighlight();
        window.__ymuxChoiceAnchor?.cancel();
        delete window.__ymuxChoiceAnchor;
        box.style.removeProperty('padding-top');
        box.innerHTML=\(json(blocks.map(\.html).joined()));
        const a=\(json(anchor.map { "entry-" + $0 })),e=a&&document.getElementById(a);
        if(e){if(\(highlight))highlight(e,true);e.scrollIntoView({block:'start'});window.__ymuxPin.end=false}
        else if(\(bottom)){window.scrollTo(0,document.documentElement.scrollHeight);window.__ymuxPin.end=true}
        else{window.scrollTo(0,0);window.__ymuxPin.end=false}
        return Array.from(box.children).map(e=>e.id)})()
        """
    }
}
