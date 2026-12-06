import Foundation

/// In-page discussion search, evaluated by the app in ledger web views (page
/// JavaScript stays disabled). Returns `[matchCount, currentIndex]`; an empty
/// query only clears earlier highlights.
public enum LedgerFindScript {
    /// Highlights every case-insensitive match in the page text and marks the
    /// current one. A match may cross inline elements, such as a code line's
    /// highlighted tokens, but not blocks (R4-10); showing it opens every
    /// collapsed section around it. `index` -1 picks the first visible match,
    /// else the nearest one above the view (the thread opens at its newest
    /// message), else the first.
    public static func source(_ query: String, index: Int, step: Int, reveal: Bool) -> String {
        script(query, within: nil, index: index, step: step, reveal: reveal)
    }

    /// `index` values that say which match of a message to start on.
    public static let firstMatch = -1, lastMatch = -2

    /// The same highlighting for a discussion page that holds only part of the thread
    /// (#237): every match on the page is marked, and `index` counts the matches inside
    /// the element `within`. Returns `[matches in the element, current index, past edge]`.
    /// Past edge is 1 when a step leaves the element's matches; the caller moves on to
    /// the next message. A message with no visible match (the query is only in a link's
    /// address, say) is scrolled to and counts as past the edge for any step.
    public static func source(_ query: String, within: String, index: Int, step: Int, reveal: Bool) -> String {
        script(query, within: within, index: index, step: step, reveal: reveal)
    }

    private static func script(_ query: String, within: String?, index: Int, step: Int, reveal: Bool) -> String {
        let q = String(data: try! JSONEncoder().encode(query), encoding: .utf8)!
        let w = within.map { String(data: try! JSONEncoder().encode($0), encoding: .utf8)! } ?? "null"
        return #"""
        (()=>{const q=\#(q),W=\#(w),R=\#(reveal);let index=\#(index),local=-1;const step=\#(step);
        const box=W===null?null:document.getElementById(W),empty=()=>{if(box&&R)box.scrollIntoView({block:'center'});return[0,-1,step?1:0]};
        for(const m of document.querySelectorAll('mark.ymux-find')){const p=m.parentNode;p.replaceChild(document.createTextNode(m.textContent),m);p.normalize()}
        if(!document.getElementById('ymux-find-style')){const s=document.createElement('style');s.id='ymux-find-style';s.textContent='mark.ymux-find{background:rgba(255,204,0,.35);color:inherit;border-radius:2px}mark.ymux-find.current{background:#ffcc00;color:#000}';document.head.appendChild(s)}
        if(!q)return[0,-1];
        const re=new RegExp(q.replace(/[.*+?^${}()|[\]\\]/g,'\\$&'),'giu'),walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT,{acceptNode:n=>n.parentElement.closest('.tools,style,textarea,[data-app],.app-note')?NodeFilter.FILTER_REJECT:NodeFilter.FILTER_ACCEPT}),nodes=[],starts=[];
        while(walker.nextNode())nodes.push(walker.currentNode);
        const B='td,th,p,li,pre,h1,h2,h3,h4,h5,h6,summary,blockquote,figcaption,div,section,article,tr,table,dt,dd';let text='',block;
        for(const n of nodes){const b=n.parentElement.closest(B);if(starts.length&&b!==block)text+='\u0000';block=b;starts.push(text.length);text+=n.nodeValue}
        const found=[];for(const r of text.matchAll(re))if(r[0].length)found.push([r.index,r.index+r[0].length]);
        if(!found.length)return W===null?[0,-1]:empty();
        const marks=found.map(()=>[]);let k=0;
        for(let i=0;i<nodes.length;i++){const n=nodes[i],s=starts[i],e=s+n.nodeValue.length;while(k<found.length&&found[k][1]<=s)k++;
        const parts=[];for(let j=k;j<found.length&&found[j][0]<e;j++)parts.push([Math.max(found[j][0],s)-s,Math.min(found[j][1],e)-s,j]);
        if(!parts.length)continue;const t=n.nodeValue,f=document.createDocumentFragment();let last=0;
        for(const[a,b,j]of parts){f.append(t.slice(last,a));const m=document.createElement('mark');m.className='ymux-find';m.textContent=t.slice(a,b);f.append(m);marks[j].push(m);last=b}
        f.append(t.slice(last));n.replaceWith(f)}
        const first=marks.map(m=>m[0]),count=found.length;
        if(W!==null){const inside=[];first.forEach((m,i)=>{if(box&&box.contains(m))inside.push(i)});if(!inside.length)return empty();
        local=index===\#(lastMatch)?inside.length-1:index<0?0:index+step;if(local<0||local>=inside.length)return[inside.length,index,1];index=inside[local];var within=inside.length}
        else if(index<0||index>=count){index=first.findIndex(m=>{const r=m.getBoundingClientRect();return r.bottom>0&&r.top<innerHeight});if(index<0)for(let i=count-1;i>=0;i--)if(first[i].getBoundingClientRect().bottom<=0){index=i;break}if(index<0)index=0}else index=(index+step+count)%count;
        for(const m of marks[index])m.classList.add('current');
        if(R){for(let d=first[index].parentElement.closest('details');d;d=d.parentElement&&d.parentElement.closest('details'))d.open=true;first[index].scrollIntoView({block:'center'})}
        return W===null?[count,index]:[within,local,0]})()
        """#
    }
}
