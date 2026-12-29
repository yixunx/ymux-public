import SwiftUI
import AppKit
import YmuxCore
import YmuxCanvas

enum CanvasScope: Hashable { case goal(String), all }

/// A board you arrange. Auto-layout places what you haven't moved; dragging pins
/// a card; frames and notes group and annotate. Zooming out shows less detail
/// instead of shrinking text.
struct NextCanvas: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    let scope: CanvasScope
    @ObservedObject private var boards = CanvasBoards.shared
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    @State private var camera = CanvasCamera()
    @State private var live: LiveDrag?
    @State private var editingNote: String?
    @State private var noteText = ""
    @State private var renamingFrame: String?
    @State private var frameTitle = ""
    @State private var includeArchived = false
    /// Overview hides finished goals' agents unless asked (#232).
    @State private var includeFinished = false
    @State private var fittedKey = ""
    @State private var modelTarget: Session?
    @State private var viewport = CGSize.zero
    /// Until the user pans or zooms, keep the board fitted as the pane settles and resizes.
    @State private var userMovedCamera = false

    private var key: String { if case .goal(let id) = scope { return "goal:" + id }; return "overview" }
    private var board: CanvasBoard { boards.board(key) }
    /// The session that opens with this goal (a navigation preference, not a position).
    private var pinnedSessionID: String? { if case .goal(let id) = scope { return workspaceView.pinnedSessionID(for: id) }; return nil }
    private var card: CGSize { BoardLayout.card }
    /// Overview has agents only on done goals, which it hides by default.
    private var hidesFinishedGoals: Bool { scope == .all && !includeFinished && !workspaceView.overviewSessions(includeArchived: includeArchived, includeFinished: true).isEmpty }

    // MARK: Content

    private var sessions: [Session] {
        switch scope {
        case .goal(let id):
            let agents = workspaceView.goalCanvasSessions(id, includeArchived: includeArchived).filter { !$0.isHistoryOnly }
            // With archived agents shown, the goal's earlier leads too, each saying why it was replaced (#314).
            guard includeArchived else { return agents }
            let shown = Set(agents.map(\.id))
            return agents + workspaceView.formerLeads(id).filter { !shown.contains($0.id) }
        case .all: return workspaceView.overviewSessions(includeArchived: includeArchived, includeFinished: includeFinished)
        }
    }
    /// Overview groups each goal's agents; a goal scope is a single tree.
    private var clusters: [Cluster] {
        let visible = sessions
        guard scope == .all else { return [Cluster(id: key, goal: nil, ids: visible.map(\.id))] }
        var order: [String] = []
        var members: [String: [String]] = [:]
        for s in visible {
            let id = s.coordinatorGoalID ?? s.goalID ?? (s.isStandalone ? "standalone" : "general")
            if members[id] == nil { order.append(id) }
            members[id, default: []].append(s.id)
        }
        let goals = workspaceView.state.goals ?? []
        let rank: (String) -> Int = { id in
            if id == "general" { return -1 }
            guard let goal = goals.first(where: { $0.id == id }) else { return 99 }
            return self.workspaceView.phase(of: goal).rawValue
        }
        return order.sorted { rank($0) < rank($1) }.map { key in Cluster(id: key, goal: goals.first { $0.id == key }, ids: members[key] ?? []) }
    }
    private func autoLayout(_ clusters: [Cluster]) -> [String: CGPoint] {
        let parent: (String) -> String? = { id in self.workspaceView.session(id)?.parentID }
        var positions: [String: CGPoint] = [:]
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        let wrap: CGFloat = 2400, inset: CGFloat = scope == .all ? 28 : 0, header: CGFloat = scope == .all ? 40 : 0
        for cluster in clusters {
            let tree = BoardLayout.tree(cluster.ids, parent: parent)
            let minimum: CGFloat = cluster.goal == nil ? 0 : 420
            let width = max(minimum, tree.bounds.width + inset * 2), height = tree.bounds.height + inset * 2 + header
            let shift = (width - tree.bounds.width - inset * 2) / 2
            if x > 0 && x + width > wrap { x = 0; y += rowHeight + 60; rowHeight = 0 }
            for (id, p) in tree.positions {
                positions[id] = CGPoint(x: p.x - tree.bounds.minX + x + inset + shift, y: p.y - tree.bounds.minY + y + inset + header)
            }
            x += width + 60; rowHeight = max(rowHeight, height)
        }
        return positions
    }

    var body: some View {
        let clusters = self.clusters
        let auto = autoLayout(clusters)
        let settled = resolved(auto, includingLive: false)
        let positions = resolved(auto)
        let goalFrames = scope == .all ? clusters.compactMap { cluster -> GoalFrame? in
            guard let goal = cluster.goal else { return nil }
            let rect = BoardLayout.bounds(of: positions.filter { cluster.ids.contains($0.key) })
            guard !rect.isNull else { return nil }
            var frame = rect.insetBy(dx: -28, dy: -28)
            frame.origin.y -= 40; frame.size.height += 40
            if frame.width < 420 { frame = frame.insetBy(dx: (frame.width - 420) / 2, dy: 0) }
            return GoalFrame(goal: goal, rect: frame, ids: cluster.ids)
        } : []
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                theme.canvasColor
                grid
                ForEach(goalFrames) { frame in goalFrameView(frame) }
                ForEach(board.frames) { frame in userFrameView(frame) }
                edges(positions, clusters: clusters)
                ForEach(board.notes) { note in noteView(note) }
                ForEach(sessions) { session in
                    if let p = positions[session.id] {
                        let rect = screenRect(center: p, size: card)
                        NextCanvasCard(model: model, output: model.liveOutput, session: session, name: cardName(session), size: rect.size, zoom: camera.zoom, pinnedToGoal: pinnedSessionID == session.id)
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                            .shadow(color: .black.opacity(live?.cards.contains(session.id) == true ? 0.3 : 0), radius: 10, y: 4)
                    }
                }
                CanvasInputLayer(camera: camera, hit: { hit($0, positions: positions, goalFrames: goalFrames) },
                                 onCamera: { camera = $0; userMovedCamera = true },
                                 onBegin: { begin($0, at: $1, positions: positions, goalFrames: goalFrames) },
                                 onMove: { move(to: $0) },
                                 // Drop from where cards were before this drag; `positions` already includes its offset.
                                 onEnd: { end(at: $0, positions: settled) },
                                 onClick: { click($0, count: $1, at: $2) },
                                 onMenu: { menu(for: $0, at: $1, positions: positions) },
                                 tips: sessions.filter(workspaceView.showsHibernated).compactMap { s in positions[s.id].flatMap { p in s.hibernatedAt.map { CanvasTip(rect: screenRect(center: p, size: card), since: $0, waitsForYou: workspaceView.waitsForYourReply(s)) } } })
                overlays
                if sessions.isEmpty && board.notes.isEmpty && board.frames.isEmpty {
                    ContentUnavailableView("Nothing here yet", systemImage: "square.dashed", description: Text(scope == .all ? (hidesFinishedGoals ? "Done goals are hidden. Choose Show done goals from the ⋯ menu to see them." : "Agents appear here as goals start work.") : "This goal's agents appear here once its lead agent starts."))
                        .allowsHitTesting(false)
                }
                hud(geometry.size, positions: positions)
            }
            .clipped()
            .onAppear { fitIfNeeded(positions, size: geometry.size) }
            .onChange(of: geometry.size) { _, size in fitIfNeeded(positions, size: size) }
            .onChange(of: key) { _, _ in fittedKey = ""; userMovedCamera = false; fitIfNeeded(positions, size: geometry.size) }
            // View → Zoom In/Out/Fit (⌘+/⌘−/⌘0) reach the visible canvas.
            .onReceive(NotificationCenter.default.publisher(for: .canvasZoom)) { note in
                guard workspace.receivesRequests else { return }
                switch note.object as? CanvasZoom {
                case .zoomIn: zoom(by: 1.25)
                case .zoomOut: zoom(by: 1 / 1.25)
                case .fit: userMovedCamera = false; fit(positions)
                case nil: break
                }
            }
        }
        .keyboardRegion(.canvas)
        .sheet(item: $modelTarget) { ChangeModelView(model: model, sessionID: $0.id) }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ymuxCaptureZoom"))) { note in
            if let value = note.object as? CGFloat { userMovedCamera = true; camera.zoom(to: value, at: CGPoint(x: viewport.width / 2, y: viewport.height / 2)) }
        }
        #endif
    }

    /// A lead agent is "Lead agent" where its goal is obvious; elsewhere it's named by its goal.
    private func cardName(_ s: Session) -> String {
        guard let goalID = s.coordinatorGoalID else { return workspaceView.agentName(s) }
        if scope == .all || scope == .goal(goalID) { return "Lead agent" }
        return workspaceView.goal(goalID)?.title ?? s.title
    }

    // MARK: Geometry

    private func resolved(_ auto: [String: CGPoint], includingLive: Bool = true) -> [String: CGPoint] {
        var result = auto
        for (id, p) in board.pins where result[id] != nil { result[id] = p }
        if includingLive, let live, live.kind == .move { for id in live.cards { if let p = result[id] { result[id] = p + live.delta } } }
        return result
    }
    private func screenRect(center: CGPoint, size: CGSize) -> CGRect {
        let c = camera.screen(center)
        return CGRect(x: c.x - size.width * camera.zoom / 2, y: c.y - size.height * camera.zoom / 2, width: size.width * camera.zoom, height: size.height * camera.zoom)
    }
    private func screenRect(_ world: CGRect) -> CGRect {
        let o = camera.screen(world.origin)
        return CGRect(x: o.x, y: o.y, width: world.width * camera.zoom, height: world.height * camera.zoom)
    }
    private func liveRect(_ id: String, _ rect: CGRect) -> CGRect {
        guard let live, live.frames.contains(id) || live.notes.contains(id) else { return rect }
        switch live.kind {
        case .move: return rect.offsetBy(dx: live.delta.x, dy: live.delta.y)
        case .resize: return CGRect(origin: rect.origin, size: CGSize(width: max(160, rect.width + live.delta.x), height: max(90, rect.height + live.delta.y)))
        default: return rect
        }
    }
    private func fitIfNeeded(_ positions: [String: CGPoint], size: CGSize) {
        viewport = size
        guard size.width > 100, size.height > 100, fittedKey != key || !userMovedCamera else { return }
        fittedKey = key; fit(positions)
    }
    /// Fit, but never below a readable zoom: centre on what matters instead.
    private func fit(_ positions: [String: CGPoint]) {
        var bounds = BoardLayout.bounds(of: positions)
        for frame in board.frames { bounds = bounds.union(frame.rect) }
        for note in board.notes { bounds = bounds.union(note.rect) }
        guard !bounds.isNull, viewport.width > 1 else { camera = CanvasCamera(offset: CGPoint(x: viewport.width / 2, y: viewport.height / 2)); return }
        let scale = min((viewport.width - 120) / bounds.width, (viewport.height - 140) / bounds.height)
        let zoom = min(1, max(0.7, scale))
        camera = CanvasCamera(zoom: zoom)
        let focus: CGPoint = {
            guard scale < 0.7 else { return CGPoint(x: bounds.midX, y: bounds.midY) }
            if let id = workspace.selectedID(model), let p = positions[id] { return p }
            return CGPoint(x: bounds.minX + (viewport.width / zoom) / 2 - 40, y: bounds.minY + (viewport.height / zoom) / 2 - 40)
        }()
        camera.center(on: focus, viewport: viewport)
    }

    // MARK: Layers

    private var grid: some View {
        Canvas { context, size in
            var step = 32 * camera.zoom
            while step < 18 { step *= 2 }
            let x0 = camera.offset.x.truncatingRemainder(dividingBy: step), y0 = camera.offset.y.truncatingRemainder(dividingBy: step)
            for x in stride(from: x0 < 0 ? x0 + step : x0, through: size.width, by: step) {
                for y in stride(from: y0 < 0 ? y0 + step : y0, through: size.height, by: step) {
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.4, height: 1.4)), with: .color(.secondary.opacity(0.25)))
                }
            }
        }.allowsHitTesting(false)
    }
    private func edges(_ positions: [String: CGPoint], clusters: [Cluster]) -> some View {
        var clusterOf: [String: String] = [:]
        for cluster in clusters { for id in cluster.ids { clusterOf[id] = cluster.id } }
        return Canvas { context, _ in
            for s in sessions {
                // The overview shows each goal's team; links between goals would only add crossing lines.
                guard let parent = s.parentID, clusterOf[parent] == clusterOf[s.id], let a = positions[parent], let b = positions[s.id] else { continue }
                let start = camera.screen(CGPoint(x: a.x, y: a.y + card.height / 2)), end = camera.screen(CGPoint(x: b.x, y: b.y - card.height / 2))
                var path = Path()
                if abs(start.x - end.x) < 1 || end.y <= start.y { path.move(to: start); path.addLine(to: end) }
                else {
                    let mid = (start.y + end.y) / 2
                    path.move(to: start); path.addLine(to: CGPoint(x: start.x, y: mid)); path.addLine(to: CGPoint(x: end.x, y: mid)); path.addLine(to: end)
                }
                context.stroke(path, with: .color(.secondary.opacity(0.35)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
            }
        }.allowsHitTesting(false)
    }
    private func goalFrameView(_ frame: GoalFrame) -> some View {
        let rect = screenRect(frame.rect)
        let phase = workspaceView.phase(of: frame.goal)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.025))
            RoundedRectangle(cornerRadius: 14).strokeBorder(phase == .needsYou ? theme.attentionColor.opacity(0.45) : theme.borderColor, lineWidth: 1)
            HStack(spacing: 6) {
                phase.mark
                Text(frame.goal.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if phase == .needsYou, workspaceView.goalHasRunningWork(frame.goal) { GoalPhase.working.mark }
                if phase == .needsYou {
                    let summary = model.projection.goals[frame.goal.id]
                    NeedsYouBadge(count: workspaceView.needsYouCount(frame.goal), shade: summary?.needsYouShade ?? 0, since: summary?.waitingSince)
                }
            }.padding(.horizontal, 12).padding(.top, 10).frame(maxWidth: max(0, rect.width), alignment: .leading)
        }
        .frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY).allowsHitTesting(false)
    }
    private func userFrameView(_ frame: BoardFrame) -> some View {
        let rect = screenRect(liveRect(frame.id, frame.rect))
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12).fill(theme.accentColor.opacity(0.05))
            RoundedRectangle(cornerRadius: 12).strokeBorder(theme.accentColor.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
            if renamingFrame != frame.id {
                Text(frame.title.isEmpty ? "Untitled" : frame.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    .lineLimit(1).padding(.horizontal, 12).padding(.top, 9).frame(maxWidth: max(0, rect.width), alignment: .leading)
            }
            Image(systemName: "arrow.down.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                .frame(width: rect.width, height: rect.height, alignment: .bottomTrailing).padding(-6)
        }
        .frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY).allowsHitTesting(false)
    }
    private func noteView(_ note: BoardNote) -> some View {
        let rect = screenRect(liveRect(note.id, note.rect))
        let size = max(10, min(14, 13 * camera.zoom))
        return Text(editingNote == note.id ? "" : (note.text.isEmpty ? "Double-click to write" : note.text))
            .font(.system(size: size)).foregroundStyle(note.text.isEmpty ? .secondary : .primary)
            .padding(10).frame(width: rect.width, height: rect.height, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 6).fill(theme.attentionColor.opacity(0.16)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.attentionColor.opacity(0.35)))
            .clipped().position(x: rect.midX, y: rect.midY).allowsHitTesting(false)
    }
    @ViewBuilder private var overlays: some View {
        if let id = editingNote, let note = board.notes.first(where: { $0.id == id }) {
            let rect = screenRect(note.rect)
            TextEditor(text: $noteText).font(.system(size: 13)).scrollContentBackground(.hidden).padding(6)
                .frame(width: max(160, rect.width), height: max(90, rect.height))
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.surfaceColor))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.focusColor))
                .position(x: rect.midX, y: rect.midY)
                .onExitCommand { commitNote() }
            Button("Done") { commitNote() }.keyboardShortcut(Shortcuts.button(.send)).controlSize(.small)
                .position(x: rect.maxX - 30, y: rect.maxY + 16)
        }
        if let id = renamingFrame, let frame = board.frames.first(where: { $0.id == id }) {
            let rect = screenRect(frame.rect)
            TextField("Frame title", text: $frameTitle).textFieldStyle(.roundedBorder).frame(width: min(320, max(160, rect.width - 20)))
                .position(x: rect.minX + min(320, max(160, rect.width - 20)) / 2 + 10, y: rect.minY + 18)
                .onSubmit { commitFrameTitle() }.onExitCommand { renamingFrame = nil }
        }
    }
    private func hud(_ size: CGSize, positions: [String: CGPoint]) -> some View {
        HStack(spacing: 2) {
            Button { zoom(by: 1 / 1.25) } label: { Image(systemName: "minus") }.help(Shortcuts.help("Zoom out", .zoomOut))
            Button { camera.zoom(to: 1, at: CGPoint(x: viewport.width / 2, y: viewport.height / 2)) } label: { Text("\(Int((camera.zoom * 100).rounded()))%").monospacedDigit().frame(minWidth: 38) }.help("Actual size")
            Button { zoom(by: 1.25) } label: { Image(systemName: "plus") }.help(Shortcuts.help("Zoom in", .zoomIn))
            Divider().frame(height: 14)
            Button { userMovedCamera = false; fit(positions) } label: { Image(systemName: "arrow.up.left.and.down.right.magnifyingglass") }.help(Shortcuts.help("Fit to window", .zoomFit))
            Menu {
                Button("New note") { addNote(at: camera.world(CGPoint(x: viewport.width / 2, y: viewport.height / 2))) }
                Button("New frame") { addFrame(at: camera.world(CGPoint(x: viewport.width / 2, y: viewport.height / 2))) }
                Divider()
                Button("Tidy up") { boards.update(key) { $0.pins = [:] } }.disabled(board.pins.isEmpty)
                Toggle("Show archived agents", isOn: $includeArchived)
                if scope == .all { Toggle("Show done goals", isOn: $includeFinished) }
            } label: { Image(systemName: "ellipsis") }.menuIndicator(.hidden).fixedSize().help("Canvas")
        }
        .buttonStyle(.borderless).controlSize(.small)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(theme.borderColor))
        .padding(12)
        .frame(width: size.width, height: size.height, alignment: .bottomTrailing)
    }
    private func zoom(by factor: CGFloat) { userMovedCamera = true; camera.zoom(to: camera.zoom * factor, at: CGPoint(x: viewport.width / 2, y: viewport.height / 2)) }

    // MARK: Interaction

    private func hit(_ point: CGPoint, positions: [String: CGPoint], goalFrames: [GoalFrame]) -> CanvasHit? {
        let world = camera.world(point)
        for note in board.notes.reversed() {
            let r = note.rect
            if CGRect(x: r.maxX - 14, y: r.maxY - 14, width: 18, height: 18).contains(world) { return .init(kind: .noteResize, id: note.id) }
            if r.contains(world) { return .init(kind: .note, id: note.id) }
        }
        for s in sessions.reversed() {
            if let p = positions[s.id], CGRect(x: p.x - card.width / 2, y: p.y - card.height / 2, width: card.width, height: card.height).contains(world) { return .init(kind: .card, id: s.id) }
        }
        for frame in board.frames.reversed() {
            let r = frame.rect
            if CGRect(x: r.maxX - 16, y: r.maxY - 16, width: 20, height: 20).contains(world) { return .init(kind: .frameResize, id: frame.id) }
            if CGRect(x: r.minX, y: r.minY, width: r.width, height: 36).contains(world) { return .init(kind: .frame, id: frame.id) }
        }
        for frame in goalFrames.reversed() where CGRect(x: frame.rect.minX, y: frame.rect.minY, width: frame.rect.width, height: 40).contains(world) {
            return .init(kind: .goalFrame, id: frame.goal.id)
        }
        for frame in board.frames.reversed() where frame.rect.contains(world) { return .init(kind: .frameBody, id: frame.id) }
        return nil
    }
    private func begin(_ hit: CanvasHit, at point: CGPoint, positions: [String: CGPoint], goalFrames: [GoalFrame]) {
        let start = camera.world(point)
        switch hit.kind {
        case .card: live = LiveDrag(kind: .move, start: start, cards: [hit.id])
        case .note: live = LiveDrag(kind: .move, start: start, notes: [hit.id])
        case .noteResize: live = LiveDrag(kind: .resize, start: start, notes: [hit.id])
        case .frameResize: live = LiveDrag(kind: .resize, start: start, frames: [hit.id])
        case .frame:
            guard let frame = board.frames.first(where: { $0.id == hit.id }) else { return }
            // A frame carries what's inside it.
            live = LiveDrag(kind: .move, start: start,
                            cards: Set(positions.filter { frame.rect.contains($0.value) }.keys),
                            frames: [hit.id], notes: Set(board.notes.filter { frame.rect.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }.map(\.id)))
        case .goalFrame:
            guard let frame = goalFrames.first(where: { $0.goal.id == hit.id }) else { return }
            live = LiveDrag(kind: .move, start: start, cards: Set(frame.ids))
        case .frameBody: break
        }
    }
    private func move(to point: CGPoint) {
        guard var drag = live else { return }
        let world = camera.world(point)
        drag.delta = CGPoint(x: world.x - drag.start.x, y: world.y - drag.start.y)
        live = drag
    }
    private func end(at point: CGPoint, positions: [String: CGPoint]) {
        guard let drag = live else { return }
        move(to: point)
        let delta = live?.delta ?? .zero
        live = nil
        guard hypot(delta.x, delta.y) > 0.5 else { return }
        boards.update(key) { board in
            switch drag.kind {
            case .move:
                for id in drag.cards { if let p = positions[id] { board.pins[id] = p + delta } }
                for i in board.frames.indices where drag.frames.contains(board.frames[i].id) { board.frames[i].rect = board.frames[i].rect.offsetBy(dx: delta.x, dy: delta.y) }
                for i in board.notes.indices where drag.notes.contains(board.notes[i].id) { board.notes[i].rect = board.notes[i].rect.offsetBy(dx: delta.x, dy: delta.y) }
            case .resize:
                func grow(_ r: CGRect) -> CGRect { CGRect(origin: r.origin, size: CGSize(width: max(160, r.width + delta.x), height: max(90, r.height + delta.y))) }
                for i in board.frames.indices where drag.frames.contains(board.frames[i].id) { board.frames[i].rect = grow(board.frames[i].rect) }
                for i in board.notes.indices where drag.notes.contains(board.notes[i].id) { board.notes[i].rect = grow(board.notes[i].rect) }
            case .pan: break
            }
        }
    }
    private func click(_ hit: CanvasHit?, count: Int, at point: CGPoint) {
        if editingNote != nil { commitNote() }
        if renamingFrame != nil { commitFrameTitle() }
        guard let hit else { if count == 2 { addNote(at: camera.world(point)) }; return }
        switch hit.kind {
        case .card: count == 2 ? model.ui.openConversation(hit.id) : (model.ui.selectedID = hit.id)
        case .note where count == 2: noteText = board.notes.first { $0.id == hit.id }?.text ?? ""; editingNote = hit.id
        case .frame where count == 2: frameTitle = board.frames.first { $0.id == hit.id }?.title ?? ""; renamingFrame = hit.id
        case .goalFrame: if scope == .all { model.ui.openGoalDiscussion(hit.id) }
        default: break
        }
    }
    private func menu(for hit: CanvasHit?, at point: CGPoint, positions: [String: CGPoint]) -> [CanvasMenuItem] {
        let world = camera.world(point)
        guard let hit else {
            return [CanvasMenuItem("New note here") { addNote(at: world) }, CanvasMenuItem("New frame here") { addFrame(at: world) }, .separator,
                    CanvasMenuItem("Tidy up", enabled: !board.pins.isEmpty) { boards.update(key) { $0.pins = [:] } }]
        }
        switch hit.kind {
        case .card:
            guard let s = workspaceView.session(hit.id) else { return [] }
            var items = [CanvasMenuItem("Open terminal") { model.ui.openConversation(s.id) }]
            if s.activeTurn != nil { items.append(CanvasMenuItem("Interrupt") { model.ui.perform { try await model.interrupt(s.id) } }) }
            if s.isHibernated { items.append(CanvasMenuItem("Resume", enabled: AgentActions.canResume(model, s)) { AgentActions.resume(model, s) }) }
            items.append(CanvasMenuItem("Change model…", enabled: !s.archived) { modelTarget = s })
            if case .goal(let goalID) = scope {
                let pinned = pinnedSessionID == s.id
                items.append(CanvasMenuItem(pinned ? "Unpin from Goal" : "Pin to Goal", enabled: pinned || !s.archived) {
                    do { try model.pinSession(pinned ? nil : s.id, forGoal: goalID) } catch { model.ui.errorMessage = error.localizedDescription }
                })
            }
            items.append(CanvasMenuItem(s.archived ? "Unarchive" : "Archive", enabled: s.archived || model.canArchiveSettledSession(s)) {
                do { try model.archiveSettledSession(s.id) } catch { model.ui.errorMessage = error.localizedDescription }
            })
            if board.pins[s.id] != nil { items += [.separator, CanvasMenuItem("Return to automatic position") { boards.update(key) { $0.pins[s.id] = nil } }] }
            if let goalID = s.coordinatorGoalID, scope == .all { items += [.separator, CanvasMenuItem("Open goal") { model.ui.openGoalDiscussion(goalID) }] }
            return items
        case .note, .noteResize:
            return [CanvasMenuItem("Edit note") { noteText = board.notes.first { $0.id == hit.id }?.text ?? ""; editingNote = hit.id },
                    CanvasMenuItem("Delete note") { boards.update(key) { $0.notes.removeAll { $0.id == hit.id } } }]
        case .frame, .frameBody, .frameResize:
            return [CanvasMenuItem("Rename frame") { frameTitle = board.frames.first { $0.id == hit.id }?.title ?? ""; renamingFrame = hit.id },
                    CanvasMenuItem("New note here") { addNote(at: world) },
                    .separator,
                    CanvasMenuItem("Delete frame (keeps its contents)") { boards.update(key) { $0.frames.removeAll { $0.id == hit.id } } }]
        case .goalFrame:
            return [CanvasMenuItem("Open goal") { model.ui.openGoalDiscussion(hit.id) }]
        }
    }
    private func addNote(at world: CGPoint) {
        let note = BoardNote(text: "", rect: CGRect(x: world.x - 100, y: world.y - 50, width: 200, height: 110))
        boards.update(key) { $0.notes.append(note) }
        noteText = ""; editingNote = note.id
    }
    private func addFrame(at world: CGPoint) {
        let frame = BoardFrame(title: "", rect: CGRect(x: world.x - 320, y: world.y - 200, width: 640, height: 400))
        boards.update(key) { $0.frames.insert(frame, at: 0) }
        frameTitle = ""; renamingFrame = frame.id
    }
    private func commitNote() {
        guard let id = editingNote else { return }
        let text = noteText; editingNote = nil
        boards.update(key) { board in if let i = board.notes.firstIndex(where: { $0.id == id }) { board.notes[i].text = text } }
    }
    private func commitFrameTitle() {
        guard let id = renamingFrame else { return }
        let title = frameTitle; renamingFrame = nil
        boards.update(key) { board in if let i = board.frames.firstIndex(where: { $0.id == id }) { board.frames[i].title = title } }
    }
}

private struct Cluster: Identifiable { let id: String; let goal: Goal?; let ids: [String] }
private struct GoalFrame: Identifiable { let goal: Goal; let rect: CGRect; let ids: [String]; var id: String { goal.id } }

struct LiveDrag {
    enum Kind { case move, resize, pan }
    var kind: Kind
    var start: CGPoint
    var cards: Set<String> = []
    var frames: Set<String> = []
    var notes: Set<String> = []
    var delta = CGPoint.zero
}

private func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }

/// A card that chooses its content from its on-screen size: a dot and title
/// when far away, the live "now" line in the middle, recent output up close.
struct NextCanvasCard: View {
    @LiveModel var model: any WorkspaceHost
    private var workspaceView: WorkspaceView { model.view }
    /// Observed per card, so streaming output redraws only the cards that show it.
    @ObservedObject var output: LiveOutput
    let session: Session
    let name: String
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspaceWindow) private var workspace
    let size: CGSize
    let zoom: CGFloat
    var pinnedToGoal = false
    var body: some View {
        let phase = workspaceView.phase(of: session)
        let selected = workspace.selectedID(model) == session.id
        let needsYou = phase == .needsYou
        VStack(alignment: .leading, spacing: 4) {
            if size.height < 46 {
                HStack(alignment: .top, spacing: 4) {
                    if size.width >= 80 { workspaceView.mark(of: session) }
                    Text(name).font(.system(size: 10.5, weight: .semibold)).lineLimit(size.height >= 34 ? 2 : 1)
                }
            } else {
                HStack(alignment: .top, spacing: 6) {
                    workspaceView.mark(of: session).padding(.top, 1)
                    Text(name).font(.system(size: size.width < 200 ? 12 : 13, weight: .semibold)).lineLimit(size.height < 80 ? 1 : 2)
                    Spacer(minLength: 0)
                    if session.unread { Circle().fill(theme.unreadColor).frame(width: 6, height: 6).padding(.top, 5) }
                }
                if size.height >= 60, let now = nowLine {
                    Text(now).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(size.height >= 120 ? 2 : 1)
                }
                if size.height >= 76 {
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        ModelChip(session: session)
                        Spacer(minLength: 0)
                        if pinnedToGoal { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary).help("Opens with this goal") }
                        // Ages by the minute: the card redraws when its agent changes, not on the clock.
                        TimelineView(.everyMinute) { _ in Text(session.updatedAt, format: .relative(presentation: .named, unitsStyle: .abbreviated)) }.font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                if size.height >= 150, !latestOutput.isEmpty {
                    Text(tail).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.05)))
                }
            }
        }
        .padding(.horizontal, size.height < 46 ? 8 : 11).padding(.vertical, size.height < 46 ? 4 : 9)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(needsYou ? theme.attentionColor.opacity(0.14) : theme.surfaceColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? theme.focusColor : needsYou ? theme.attentionColor.opacity(0.6) : theme.borderColor, lineWidth: selected ? 2 : 1))
        .opacity(session.archived ? 0.55 : workspaceView.showsHibernated(session) ? 0.7 : 1)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + ", " + workspaceView.statusTitle(of: session))
    }
    private var nowLine: String? {
        let phase = workspaceView.phase(of: session)
        // A lead ymux replaced says why (#314).
        if session.archived, let reason = session.replacedReason { return "Replaced: " + reason }
        if phase == .needsYou { return workspaceView.attention.first { $0.sessionID == session.id }?.title ?? "Waiting for your answer" }
        if phase == .running && !session.intent.isEmpty || size.height >= 150 { return session.intent.isEmpty ? nil : session.intent }
        let last = recentOutput.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init)
        return last ?? (session.intent.isEmpty ? nil : session.intent)
    }
    private var latestOutput: String { output.text[session.id] ?? session.latestOutput }
    /// Cards show at most the last few lines, so don't split all of a long output on every refresh.
    private var recentOutput: Substring { latestOutput.suffix(2000) }
    private var tail: String { recentOutput.split(whereSeparator: \.isNewline).suffix(4).joined(separator: "\n") }
}

// MARK: Input

struct CanvasHit: Equatable {
    enum Kind { case card, note, noteResize, frame, frameBody, frameResize, goalFrame }
    let kind: Kind
    let id: String
}
struct CanvasTip: Equatable {
    let rect: CGRect
    /// When its agent was hibernated, and whether the user's reply resumes it.
    let since: Date
    var waitsForYou = false
}
struct CanvasMenuItem {
    let title: String
    var enabled = true
    let action: () -> Void
    init(_ title: String, enabled: Bool = true, action: @escaping () -> Void) { self.title = title; self.enabled = enabled; self.action = action }
    static let separator = CanvasMenuItem("-") {}
}

/// Pointer input measured in a stationary viewport. Empty space pans; objects
/// drag; scroll pans; pinch or ⌘-scroll zooms.
private struct CanvasInputLayer: NSViewRepresentable {
    let camera: CanvasCamera
    let hit: (CGPoint) -> CanvasHit?
    let onCamera: (CanvasCamera) -> Void
    let onBegin: (CanvasHit, CGPoint) -> Void
    let onMove: (CGPoint) -> Void
    let onEnd: (CGPoint) -> Void
    let onClick: (CanvasHit?, Int, CGPoint) -> Void
    let onMenu: (CanvasHit?, CGPoint) -> [CanvasMenuItem]
    /// Tooltips of cards, which this layer covers.
    var tips: [CanvasTip] = []
    func makeNSView(context: Context) -> InputView { InputView() }
    func updateNSView(_ view: InputView, context: Context) { view.config = self; view.tips = tips }

    final class InputView: NSView, NSViewToolTipOwner {
        var config: CanvasInputLayer?
        private var down = CGPoint.zero
        private var target: CanvasHit?
        private var panOrigin: CGPoint?
        private var dragging = false
        private var space = false
        private var menuActions: [() -> Void] = []
        var tips: [CanvasTip] = [] {
            didSet {
                guard tips != oldValue else { return }
                removeAllToolTips()
                for tip in tips { addToolTip(tip.rect, owner: self, userData: nil) }
            }
        }
        func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData: UnsafeMutableRawPointer?) -> String {
            tips.first { $0.rect.contains(point) }.map { WorkspaceView.hibernationNote(since: $0.since, waitsForYou: $0.waitsForYou) } ?? ""
        }
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: space ? .openHand : .arrow) }
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            guard let config else { return }
            down = point(event); dragging = false
            target = space ? nil : config.hit(down)
            if target == nil || target?.kind == .frameBody { panOrigin = config.camera.offset; target = nil }
        }
        override func mouseDragged(with event: NSEvent) {
            guard let config else { return }
            let p = point(event)
            if !dragging, hypot(p.x - down.x, p.y - down.y) >= 3 {
                dragging = true
                if let target { config.onBegin(target, down) }
            }
            guard dragging else { return }
            if let origin = panOrigin {
                var camera = config.camera
                camera.offset = CGPoint(x: origin.x + p.x - down.x, y: origin.y + p.y - down.y)
                config.onCamera(camera); NSCursor.closedHand.set()
            } else { config.onMove(p) }
        }
        override func mouseUp(with event: NSEvent) {
            guard let config else { return }
            let p = point(event)
            if dragging { if panOrigin == nil, target != nil { config.onEnd(p) } }
            else { config.onClick(config.hit(p), event.clickCount, p) }
            target = nil; panOrigin = nil; dragging = false
            window?.invalidateCursorRects(for: self)
        }
        override func otherMouseDown(with event: NSEvent) { guard let config else { return }; down = point(event); panOrigin = config.camera.offset; dragging = true }
        override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
        override func otherMouseUp(with event: NSEvent) { panOrigin = nil; dragging = false }
        override func scrollWheel(with event: NSEvent) {
            guard let config, !dragging else { return }
            var camera = config.camera
            if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) { camera.zoomWheel(deltaY: event.scrollingDeltaY, at: point(event)) }
            else {
                let factor: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
                camera.pan(by: CGSize(width: event.scrollingDeltaX * factor, height: event.scrollingDeltaY * factor))
            }
            config.onCamera(camera)
        }
        override func magnify(with event: NSEvent) {
            guard let config else { return }
            var camera = config.camera
            camera.zoom(to: camera.zoom * (1 + event.magnification), at: point(event)); config.onCamera(camera)
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 49 { space = true; window?.invalidateCursorRects(for: self) } else { super.keyDown(with: event) }
        }
        override func keyUp(with event: NSEvent) {
            if event.keyCode == 49 { space = false; window?.invalidateCursorRects(for: self) } else { super.keyUp(with: event) }
        }
        override func menu(for event: NSEvent) -> NSMenu? {
            guard let config else { return nil }
            let p = point(event)
            let items = config.onMenu(config.hit(p), p)
            guard !items.isEmpty else { return nil }
            menuActions = []
            let menu = NSMenu()
            for item in items {
                if item.title == "-" { menu.addItem(.separator()); continue }
                let entry = NSMenuItem(title: item.title, action: item.enabled ? #selector(runMenuItem(_:)) : nil, keyEquivalent: "")
                entry.target = self; entry.tag = menuActions.count; entry.isEnabled = item.enabled
                menuActions.append(item.action); menu.addItem(entry)
            }
            menu.autoenablesItems = false
            return menu
        }
        @objc private func runMenuItem(_ sender: NSMenuItem) {
            guard menuActions.indices.contains(sender.tag) else { return }
            let action = menuActions[sender.tag]; menuActions = []; action()
        }
    }
}
