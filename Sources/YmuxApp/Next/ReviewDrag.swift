import AppKit
import SwiftUI
import YmuxCore

/// Tracks a review drag on one surface. Its source is the order the reviewer saw
/// at mouse-down. Hovering never changes the model or rearranges the outline.
@MainActor final class ReviewDrag {

    struct Scope {
        let host: any WorkspaceHost
        let goalID: String
    }

    struct Source {
        let scope: Scope
        var goal: Goal
        let guideID: String
        let listedOnly: Bool
        /// Reads the goal again at mouse-down. The sidebar's review row isn't redrawn for
        /// every change to its goal, and the order it shows is the host's current one.
        var rereads = false
    }

    private struct WeakRegion { weak var view: ReviewDropRegion.Region? }
    private var regions: [WeakRegion] = []
    private var source: Source?
    private weak var target: ReviewDropRegion.Region?
    private var desired: [String]?

    func register(_ region: ReviewDropRegion.Region) {
        regions.removeAll { $0.view == nil }
        regions.append(WeakRegion(view: region))
    }

    func begin(_ source: Source) {
        cancel()
        var source = source
        if source.rereads, let goal = source.scope.host.view.goal(source.scope.goalID) { source.goal = goal }
        self.source = source
    }

    func update(at point: NSPoint, in window: NSWindow?) {
        guard let source, let window,
              let hit = regions.lazy.compactMap(\.view).first(where: { region in
                  region.window === window && !region.isHiddenOrHasHiddenAncestor &&
                      region.bounds.intersection(region.visibleRect).contains(region.convert(point, from: nil))
              }),
              let scope = hit.scope, scope.host === source.scope.host, scope.goalID == source.scope.goalID else {
            highlight(nil)
            return
        }
        let top = (hit.convert(point, from: nil).y >= hit.bounds.midY) != hit.isFlipped
        desired = source.goal.reviewOrder(moving: source.guideID, relativeTo: hit.guideID, after: !top, listedOnly: source.listedOnly)
        highlight(desired == nil ? nil : hit, atTop: top)
    }

    func finish(reportError: @escaping (String) -> Void) {
        defer { cancel() }
        guard let source, target != nil, let desired else { return }
        let host = source.scope.host, goalID = source.scope.goalID
        let expected = source.goal.orderedReviewGuides.map(\.id)
        Task {
            do { try await host.setReviewGuideOrder(goalID: goalID, guideIDs: desired, expectedOrder: expected) }
            catch {
                host.projection.applyIfStale()
                reportError(error.localizedDescription)
            }
        }
    }

    func cancel() {
        highlight(nil)
        source = nil
        desired = nil
    }

    private func highlight(_ region: ReviewDropRegion.Region?, atTop: Bool = false) {
        if target !== region { target?.atTop = nil }
        target = region
        target?.atTop = atTop
    }
}

struct ReviewDropRegion: NSViewRepresentable {
    let drag: ReviewDrag
    let scope: ReviewDrag.Scope
    let guideID: String

    func makeNSView(context: Context) -> Region {
        let view = Region()
        drag.register(view)
        return view
    }

    func updateNSView(_ view: Region, context: Context) {
        view.scope = scope
        view.guideID = guideID
    }

    final class Region: NSView {
        var scope: ReviewDrag.Scope?
        var guideID = ""
        var atTop: Bool? { didSet { if atTop != oldValue { needsDisplay = true } } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            if let atTop { drawSidebarInsertionLine(in: bounds, atTop: atTop) }
        }
    }
}

/// An invisible drag target over the sidebar's existing indent or the tab's review icon.
struct ReviewDragHandle: NSViewRepresentable {
    let drag: ReviewDrag
    let source: ReviewDrag.Source
    let title: String
    let reportError: (String) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> Handle { Handle() }

    func updateNSView(_ view: Handle, context: Context) {
        view.drag = drag
        view.source = source
        view.onClick = onClick
        view.reportError = reportError
        view.toolTip = "Drag to reorder this review"
        view.setAccessibilityLabel("Reorder " + title)
    }

    final class Handle: SidebarDragHandleView {
        var drag: ReviewDrag?
        var source: ReviewDrag.Source?
        var reportError: (String) -> Void = { _ in }

        override func hitTest(_ point: NSPoint) -> NSView? {
            // The SwiftUI row owns its context menu, including clicks on this area.
            if let event = NSApp.currentEvent,
               event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
                return nil
            }
            return super.hitTest(point)
        }

        override func beginDrag() {
            if let source { drag?.begin(source) }
        }

        override func updateDrag(at point: NSPoint) { drag?.update(at: point, in: window) }
        override func finishDrag() { drag?.finish(reportError: reportError) }
        override func cancelDrag() { drag?.cancel() }
    }
}
