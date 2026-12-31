import SwiftUI
import AppKit
import YmuxCore

/// The count on a goal that needs you. The goals with the newest requests get
/// the theme's badge color and older ones fade toward its oldest badge color (#156, #181).
struct NeedsYouBadge: View {
    let count: Int
    var shade = 0
    /// When its goal's oldest open request arrived.
    var since: Date?
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        Text(count > 0 ? "\(count)" : "!").font(.caption2.weight(.bold)).monospacedDigit()
            .foregroundStyle(Color(nsColor: NSColor(themeHex: WorkspaceTheme.label(on: Self.hex(shade, theme: theme)))))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(Self.color(shade, theme: theme)))
            .help(help)
    }
    private var help: String {
        let requests = count == 1 ? "1 request needs you" : "\(count) requests need you"
        guard let since else { return requests }
        // Absolute, since a row redraws only when its goal changes; the color says how long.
        return "Waiting since " + since.formatted(date: Calendar.current.isDateInToday(since) ? .omitted : .abbreviated, time: .shortened) + " · " + requests
    }
    static func color(_ shade: Int, theme: WorkspaceTheme) -> Color { Color(nsColor: NSColor(themeHex: hex(shade, theme: theme))) }
    static func hex(_ shade: Int, theme: WorkspaceTheme) -> String {
        theme.needsYouBadge(age: Double(shade) / Double(Coordinator.needsYouShades - 1))
    }
}

/// A status mark: a dot for running/needs-you states, an outline for idle ones.
/// Its tone takes the theme's status colors.
struct StatusMark: View {
    enum Tone { case attention, working, neutral }
    let tone: Tone
    var active = false
    var symbol: String?
    @Environment(\.workspaceTheme) private var theme
    private var color: Color {
        switch tone {
        case .attention: theme.attentionColor
        case .working: theme.workingColor
        case .neutral: theme.secondaryTextColor
        }
    }
    var body: some View {
        Group {
            if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(color) }
            else if active {
                Circle().fill(color).frame(width: 7, height: 7)
                    .overlay(PulseRing(color: NSColor(color)).allowsHitTesting(false))
            } else { Circle().fill(color).frame(width: 7, height: 7) }
        }.frame(width: 14, height: 14)
    }
}

/// The ring that pulses out of an active status dot. Core Animation runs it in the
/// render server, so it costs the main thread nothing per frame. A SwiftUI repeating
/// animation re-rendered the window on every frame while any agent was running,
/// which delayed typing (#121).
private struct PulseRing: NSViewRepresentable {
    let color: NSColor
    func makeNSView(context: Context) -> PulseRingView { PulseRingView() }
    func updateNSView(_ view: PulseRingView, context: Context) { view.color = color }
}

final class PulseRingView: NSView {
    private let ring = CAShapeLayer()
    var color: NSColor = .systemGreen { didSet { if color != oldValue { applyColor() } } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        ring.fillColor = nil; ring.lineWidth = 2
        layer?.addSublayer(ring)
        applyColor()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// Whether the ring is animating, for the perf probe's check.
    var isPulsing: Bool { ring.animation(forKey: "pulse") != nil }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = CGPath(ellipseIn: bounds.insetBy(dx: 1, dy: 1), transform: nil)
        CATransaction.commit()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ring.removeAllAnimations()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let scale = CABasicAnimation(keyPath: "transform.scale"); scale.fromValue = 1; scale.toValue = 2.2
        let fade = CABasicAnimation(keyPath: "opacity"); fade.fromValue = 1; fade.toValue = 0
        let pulse = CAAnimationGroup()
        pulse.animations = [scale, fade]; pulse.duration = 1.6; pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(pulse, forKey: "pulse")
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); applyColor() }
    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance { ring.strokeColor = color.withAlphaComponent(0.5).cgColor }
    }
}

extension GoalPhase {
    var mark: StatusMark {
        switch self {
        case .needsYou: StatusMark(tone: .attention)
        case .working: StatusMark(tone: .working, active: true)
        case .waiting: StatusMark(tone: .neutral, symbol: "clock")
        case .idle: StatusMark(tone: .neutral, symbol: "circle")
        case .snoozed: StatusMark(tone: .neutral, symbol: "moon.zzz")
        case .done: StatusMark(tone: .neutral, symbol: "checkmark")
        }
    }
}
extension AgentPhase {
    var mark: StatusMark {
        switch self {
        case .needsYou: StatusMark(tone: .attention)
        case .running: StatusMark(tone: .working, active: true)
        case .waiting: StatusMark(tone: .neutral, symbol: "tray")
        case .idle: StatusMark(tone: .neutral, symbol: "circle")
        case .unknown: StatusMark(tone: .neutral, symbol: "questionmark")
        case .archived: StatusMark(tone: .neutral, symbol: "archivebox")
        case .history: StatusMark(tone: .neutral, symbol: "clock.arrow.circlepath")
        }
    }
}

extension WorkspaceView {
    /// An agent's mark: its phase's, or that its process is stopped until there's work (#390).
    func mark(of s: Session) -> StatusMark { phase(of: s) == .idle && showsHibernated(s) ? StatusMark(tone: .neutral, symbol: "powersleep") : phase(of: s).mark }
    /// What the mark says.
    func statusTitle(of s: Session) -> String {
        if let note = reconnectNote(s) { return note }
        guard phase(of: s) == .idle else { return phase(of: s).title }
        return wakingSessionIDs.contains(s.id) ? "Resuming…" : hibernationNote(s) ?? phase(of: s).title
    }
}

/// An agent's mark with what it says on hover; a hibernated one's says how long ago.
struct AgentMark: View {
    /// The host, not a view of it: this body reads the host's view when it's drawn, so a
    /// redraw for what it read shows the host as it is then.
    let model: any WorkspaceHost
    let session: Session
    var body: some View {
        let view = model.view
        if view.showsHibernated(session) { TimelineView(.everyMinute) { _ in view.mark(of: session).help(view.statusTitle(of: session)) } }
        else { view.mark(of: session).help(view.statusTitle(of: session)) }
    }
}

/// Provider glyph and model in a quiet monochrome chip. Provider never borrows a status color.
struct ModelChip: View {
    let session: Session
    var showsProvider = true
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        let choice = session.modelChoice
        HStack(spacing: 4) {
            if showsProvider { HarnessGlyph(provider: session.provider).frame(width: 12, height: 12) }
            Text(choice.map { $0.model + ($0.effort.isEmpty ? "" : " · " + $0.effort) } ?? "Codex default").lineLimit(1)
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(.quaternary.opacity(theme.chipFillOpacity), in: Capsule())
        .help(choice?.label ?? "Codex · provider default")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(choice?.label ?? "Codex · provider default")
    }
}
