import AppKit
import SwiftUI
import YmuxCore

/// In-app ordering uses stationary window coordinates and commits once on release.
/// No state is saved while hovering, cancelling, or dragging outside a valid row.
/// Rows are `SidebarOrder` keys, and this Mac's coordinator places every host's goals (#278).
/// A goal can join or leave a group (#373, #375). A group's header dragged onto
/// another header moves the group.
@MainActor final class GoalSidebarDrag {
    private var regions: [WeakRegion] = []
    private var sourceID: String?
    /// The source is a group's header (its group ID in `sourceID`), not a goal.
    private var sourceIsGroup = false
    private weak var target: GoalDropRegion.Region?
    func register(_ region: GoalDropRegion.Region) {
        regions.removeAll { $0.value == nil || $0.value === region }
        regions.append(WeakRegion(value: region))
    }
    func update(sourceID: String, point: NSPoint, window: NSWindow?, isGroup: Bool = false) {
        guard let window else { cancel(); return }
        self.sourceID = sourceID; sourceIsGroup = isGroup
        var placement: (region: GoalDropRegion.Region, edge: GoalDropRegion.Region.Edge)?
        let visible = regions.compactMap(\.value).filter { $0.window === window && !$0.isHiddenOrHasHiddenAncestor }
        let rows = visible.filter { !$0.sidebarBlank }
        if let hit = rows.first(where: { $0.bounds.intersection($0.visibleRect).contains($0.convert(point, from: nil)) }) {
            let local = hit.convert(point, from: nil)
            let after = hit.only.map { $0 == .after } ?? (hit.isFlipped ? local.y >= hit.bounds.midY : local.y < hit.bounds.midY)
            if let edge = edge(hit, sourceID: sourceID, after: after) { placement = (hit, edge) }
        } else if let blank = visible.first(where: \.sidebarBlank),
                  let outline = rows.lazy.compactMap({ $0.enclosingScrollView?.documentView as? NSOutlineView }).first,
                  let rect = blank.spaceBelowRows(in: outline), rect.contains(blank.convert(point, from: nil)),
                  let edge = edge(blank, sourceID: sourceID, after: false) {
            blank.highlightRect = rect
            placement = (blank, edge)
        }
        if target !== placement?.region { target?.edge = nil }
        target = placement?.region
        target?.edge = placement?.edge
    }
    /// Where a drop on `region` goes, or nil when it can't go there.
    private func edge(_ region: GoalDropRegion.Region, sourceID: String, after: Bool) -> GoalDropRegion.Region.Edge? {
        guard let model = region.model else { return nil }
        let side: GoalDropRegion.Region.Edge = after ? .after : .before
        if sourceIsGroup {
            guard let header = region.header else { return nil }
            return model.canMoveGoalGroup(sourceID, relativeTo: header, after: after) ? side : nil
        }
        if let header = region.header { return model.canDropGoal(sourceID, intoGroup: header, relativeTo: nil, after: true, among: region.visibleIDs) ? .into : nil }
        if let group = region.group {
            return model.canDropGoal(sourceID, intoGroup: group, relativeTo: region.goalID, after: after, among: region.visibleIDs) ? side : nil
        }
        if let hosts = ungroupingHosts(for: sourceID, in: region, model: model) {
            if MergedSidebar.areStatusPeersAfterUngrouping(sourceID, region.goalID, in: hosts),
               model.canDropGoal(sourceID, intoGroup: nil, relativeTo: region.goalID, after: after, among: region.visibleIDs) {
                return side
            }
            return model.canDropGoal(sourceID, intoGroup: nil, relativeTo: nil, after: false, among: []) ? .into : nil
        }
        return model.canPlaceGoal(sourceID, relativeTo: region.goalID, after: after, among: region.visibleIDs) ? side : nil
    }
    private func ungroupingHosts(for key: String, in region: GoalDropRegion.Region, model: Coordinator) -> [MergedSidebar.Host]? {
        guard region.allowsUngroup, model.goalGroupID(ofKey: key) != nil else { return nil }
        let hosts = RemoteHosts.shared.sidebarHosts(local: model.projection)
        let host = hosts.first { $0.id == SidebarOrder.host(key) }
        return host?.projection.inGroup(SidebarOrder.goalID(key)) == true ? hosts : nil
    }
    func finish() {
        defer { cancel() }
        guard let sourceID, let target, let edge = target.edge, let model = target.model else { return }
        do {
            if sourceIsGroup, let header = target.header { model.moveGoalGroup(sourceID, relativeTo: header, after: edge == .after) }
            else if let header = target.header { try model.dropGoal(sourceID, intoGroup: header, relativeTo: nil, after: true, among: target.visibleIDs) }
            else if let group = target.group {
                try model.dropGoal(sourceID, intoGroup: group, relativeTo: target.goalID, after: edge == .after, among: target.visibleIDs)
            } else if ungroupingHosts(for: sourceID, in: target, model: model) != nil {
                try model.dropGoal(sourceID, intoGroup: nil, relativeTo: edge == .into ? nil : target.goalID, after: edge == .after, among: target.visibleIDs)
            } else { try model.placeGoal(sourceID, relativeTo: target.goalID, after: edge == .after, among: target.visibleIDs) }
        } catch { model.ui.errorMessage = error.localizedDescription }
    }
    func cancel() { target?.edge = nil; target = nil; sourceID = nil; sourceIsGroup = false }
    private struct WeakRegion { weak var value: GoalDropRegion.Region? }
}

struct GoalDropRegion: NSViewRepresentable {
    let drag: GoalSidebarDrag
    let model: Coordinator
    let goalID: String
    let visibleIDs: [String]
    /// The one edge a drop here takes, whichever half of the row it's on (#309): before a goal
    /// whose reviews show under it, after it on its last review. Nil: the half decides.
    var only: Region.Edge? = nil
    /// The group whose top-level row this is (#373): a goal from elsewhere dropped here joins it.
    var group: String? = nil
    /// A group's header (#373), by group ID: a goal dropped on it joins the group, after its
    /// goals (`visibleIDs`), and another group's header dropped on it moves that group.
    var header: String? = nil
    var allowsUngroup = false
    /// The full sidebar overlay only accepts a drop in the blank space below its rows.
    var sidebarBlank = false
    /// The goals it's placed among, kept up to date by the sidebar's outline; `visibleIDs` when nil.
    var peers: SidebarPeers? = nil
    func makeNSView(context: Context) -> Region { let view = Region(); drag.register(view); return view }
    func updateNSView(_ view: Region, context: Context) {
        view.goalID = goalID; view.fixedIDs = visibleIDs; view.peers = peers; view.model = model; view.only = only; view.group = group; view.header = header
        view.allowsUngroup = allowsUngroup; view.sidebarBlank = sidebarBlank
    }
    final class Region: NSView {
        /// `into`: highlight the destination when there is no specific insertion position.
        enum Edge { case before, after, into }
        weak var model: Coordinator?
        var goalID = "", fixedIDs: [String] = []
        var peers: SidebarPeers?
        /// The goals a drop here is placed among, as they are now.
        var visibleIDs: [String] { peers?.ids ?? fixedIDs }
        var only: Edge?
        var group: String?
        var header: String?
        var allowsUngroup = false
        var sidebarBlank = false
        var highlightRect: NSRect? { didSet { if highlightRect != oldValue { needsDisplay = true } } }
        /// Measured in this overlay's non-flipped coordinates, inside the scroll viewport.
        func spaceBelowRows(in outline: NSOutlineView) -> NSRect? {
            guard let clip = outline.enclosingScrollView?.contentView, outline.numberOfRows > 0 else { return nil }
            let viewport = convert(clip.bounds, from: clip).intersection(bounds)
            let lastRow = convert(outline.rect(ofRow: outline.numberOfRows - 1), from: outline)
            let height = min(viewport.maxY, lastRow.minY) - viewport.minY
            guard height > 0 else { return nil }
            return NSRect(x: viewport.minX, y: viewport.minY, width: viewport.width, height: height)
        }
        /// Where the dragged goal would land: an insertion line on this row's top or bottom edge.
        var edge: Edge? { didSet { if edge != oldValue { needsDisplay = true } } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let edge else { return }
            if edge == .into {
                NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                NSColor.controlAccentColor.setStroke()
                let path = NSBezierPath(roundedRect: (highlightRect ?? bounds).insetBy(dx: 1.5, dy: 1.5), xRadius: 5, yRadius: 5)
                path.lineWidth = 1.5; path.fill(); path.stroke()
                return
            }
            drawSidebarInsertionLine(in: bounds, atTop: (edge == .before) != isFlipped)
        }
    }
}

@MainActor func drawSidebarInsertionLine(in bounds: NSRect, atTop: Bool) {
    let y = atTop ? bounds.maxY - 1.5 : bounds.minY + 1.5
    NSColor.controlAccentColor.set()
    NSBezierPath(ovalIn: NSRect(x: 1, y: y - 1.5, width: 3, height: 3)).fill()
    NSBezierPath(rect: NSRect(x: 3, y: y - 1, width: max(0, bounds.width - 4), height: 2)).fill()
}

struct GoalDragHandle: NSViewRepresentable {
    let drag: GoalSidebarDrag
    let goalID: String
    let title: String
    let onClick: () -> Void
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.drag = drag; view.goalID = goalID; view.onClick = onClick
        view.toolTip = "Drag to move this goal"
        view.setAccessibilityLabel("Reorder " + title)
    }
    final class Handle: SidebarDragHandleView {
        var drag: GoalSidebarDrag?
        var goalID = ""

        override func updateDrag(at point: NSPoint) { drag?.update(sourceID: goalID, point: point, window: window) }
        override func finishDrag() { drag?.finish() }
        override func cancelDrag() { drag?.cancel() }
    }
}

/// Mouse tracking shared by goal and review grips. A click selects the row, while a
/// drag waits for a release over a valid region and can be cancelled with Escape.
class SidebarDragHandleView: NSView {
    var onClick: () -> Void = {}
    private var origin: NSPoint?
    private var moved = false, cancelled = false
    private weak var previousResponder: NSResponder?

    override init(frame: NSRect) {
        super.init(frame: frame); setAccessibilityElement(true); setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    func beginDrag() {}
    func updateDrag(at point: NSPoint) {}
    func finishDrag() {}
    func cancelDrag() {}

    override func mouseDown(with event: NSEvent) {
        origin = event.locationInWindow; moved = false; cancelled = false
        previousResponder = window?.firstResponder; window?.makeFirstResponder(self)
        beginDrag()
    }
    override func mouseDragged(with event: NSEvent) {
        guard !cancelled, let origin else { return }
        if hypot(event.locationInWindow.x - origin.x, event.locationInWindow.y - origin.y) >= 4 { moved = true }
        guard moved else { return }
        autoscroll(with: event)
        updateDrag(at: event.locationInWindow)
    }
    override func mouseUp(with event: NSEvent) {
        if moved && !cancelled {
            updateDrag(at: event.locationInWindow)
            finishDrag()
        } else { cancelDrag() }
        restoreFocus()
        if !moved && !cancelled { onClick() }
        origin = nil
    }
    override func cancelOperation(_ sender: Any?) { cancelled = true; cancelDrag(); restoreFocus() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) } else { super.keyDown(with: event) }
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, origin != nil { cancelDrag(); origin = nil }
        super.viewWillMove(toWindow: newWindow)
    }
    private func restoreFocus() {
        if window?.firstResponder === self { window?.makeFirstResponder(previousResponder) }
        previousResponder = nil
    }
}

/// A group's header (#373), over its title: a click shows or hides the group, a drag moves the
/// group among the others (`GoalSidebarDrag`, onto another header's top or bottom half), and a
/// right-click opens the group's menu. AppKit, like `GoalDragHandle`, because the header has to
/// tell a click from a drag and still have its menu, which SwiftUI's button and context menu
/// under an AppKit view don't give.
struct GroupHeaderHandle: NSViewRepresentable {
    struct Item { let title: String; var enabled = true; let action: () -> Void }
    let drag: GoalSidebarDrag
    let groupID: String
    let label: String
    let expanded: Bool
    /// The menu's items, made when it opens, so they follow the groups as they are then (a
    /// header's row isn't redrawn when another group moves); nil entries are separators.
    let menu: () -> [Item?]
    let onClick: () -> Void
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {
        view.drag = drag; view.groupID = groupID; view.onClick = onClick; view.items = menu
        view.toolTip = (expanded ? "Hide" : "Show") + ". Drag to move the group."
        view.setAccessibilityLabel(label)
        view.setAccessibilityValue(expanded ? "Shown" : "Hidden")
    }
    final class Handle: NSView {
        var drag: GoalSidebarDrag?
        var groupID = ""
        var onClick: () -> Void = {}
        var items: () -> [Item?] = { [] }
        private var origin: NSPoint?
        private var moved = false
        override init(frame: NSRect) {
            super.init(frame: frame); setAccessibilityElement(true); setAccessibilityRole(.button)
        }
        required init?(coder: NSCoder) { nil }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func accessibilityPerformPress() -> Bool { onClick(); return true }
        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
            origin = event.locationInWindow; moved = false
        }
        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            if hypot(event.locationInWindow.x - origin.x, event.locationInWindow.y - origin.y) >= 4 { moved = true }
            guard moved else { return }
            autoscroll(with: event)
            drag?.update(sourceID: groupID, point: event.locationInWindow, window: window, isGroup: true)
        }
        override func mouseUp(with event: NSEvent) {
            guard origin != nil else { return }
            if moved {
                drag?.update(sourceID: groupID, point: event.locationInWindow, window: window, isGroup: true)
                drag?.finish()
            } else { onClick() }
            origin = nil
        }
        override func cancelOperation(_ sender: Any?) { drag?.cancel(); origin = nil }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil, origin != nil { drag?.cancel(); origin = nil }
            super.viewWillMove(toWindow: newWindow)
        }
        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for item in items() {
                guard let item else { menu.addItem(.separator()); continue }
                let entry = NSMenuItem(title: item.title, action: #selector(MenuAction.run), keyEquivalent: "")
                let target = MenuAction(item.action)
                entry.target = target; entry.representedObject = target; entry.isEnabled = item.enabled
                menu.addItem(entry)
            }
            return menu
        }
        /// A menu item's closure; the item keeps it alive.
        private final class MenuAction: NSObject {
            let action: () -> Void
            init(_ action: @escaping () -> Void) { self.action = action }
            @objc func run() { action() }
        }
    }
}
