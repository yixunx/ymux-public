import SwiftUI
import YmuxCore

/// The inspector belongs to one workspace window. Changing its contents leaves the
/// page (and any Inbox item) in place.
enum AgentPanelMode: Equatable {
    case agent, goalManager, newGoal, app(InlineAppController)

    var app: InlineAppController? {
        if case .app(let controller) = self { controller } else { nil }
    }
}

extension EnvironmentValues {
    @Entry var agentPanelSelection: AgentPanelSelection? = nil
}

/// Only the discussion that opened the app can update or replace it. Keeping the
/// source weak also lets a departing page retire its app without retaining WebKit.
@MainActor @Observable final class AgentPanelSelection {
    private(set) var mode = AgentPanelMode.agent
    @ObservationIgnored private(set) weak var source: LedgerStack?

    func select(_ next: AgentPanelMode, from stack: LedgerStack? = nil) {
        guard mode != next else { return }
        mode.app?.stop()
        if source !== stack { source?.markApp(nil) }
        source = stack
        mode = next
        if let app = next.app {
            stack?.markApp(app.ref.key)
            app.run()
        }
    }

    func dismissApp() {
        if mode.app != nil { select(.agent) }
    }
}

/// Above the panel while it shows something else than the page's agent: the way back to it.
struct AgentPanelModeBar: View {
    let mode: AgentPanelMode
    /// The page's agent, by name; nil when the page has none.
    let agentName: String?
    /// New goal beside the page is for an Inbox item.
    var offersNewGoal = false
    let select: (AgentPanelMode) -> Void
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        HStack(spacing: 6) {
            tab(agentName ?? "Agent", .agent, help: "Back to the page's agent (Esc)")
            tab("Goal manager", .goalManager, help: Shortcuts.help("The goal manager", .showManager))
            if offersNewGoal || mode == .newGoal { tab("New goal", .newGoal, help: Shortcuts.help("A new goal, beside this item", .inboxNewGoal)) }
            Spacer(minLength: 0)
            if mode.app != nil {
                Button { select(.agent) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Close app (Esc)").accessibilityLabel("Close app")
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain).accessibilityIdentifier("agent-panel-modes")
    }
    private func tab(_ title: String, _ value: AgentPanelMode, help: String) -> some View {
        Button { select(value) } label: {
            Text(title).font(.callout.weight(mode == value ? .semibold : .regular)).lineLimit(1)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 6).fill(mode == value ? theme.textColor.opacity(0.1) : .clear))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(mode == value ? theme.textColor.opacity(0.18) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(mode == value ? theme.textColor : theme.secondaryTextColor)
        .help(help).accessibilityAddTraits(mode == value ? .isSelected : [])
    }
}

/// The goal manager in the agent panel (#398): its terminal, and a box to message it that says
/// which Inbox item the message is about, unless you take that off.
struct GoalManagerPanel: View {
    @LiveModel var model: any WorkspaceHost
    @ObservedObject var terminals: TerminalPool
    /// The Inbox item on the page, when there is one.
    let conversationID: String
    let select: (String) -> Void
    let about: GoalManagerAbout?
    let clear: () async throws -> Void
    @State private var includesAbout = true
    @Environment(\.workspaceTheme) private var theme
    var body: some View {
        if let manager = model.view.goalManager(conversationID) {
            VStack(spacing: 0) {
                NextAgentInspector(model: model, terminals: terminals, sessionID: manager.id, selectManager: select)
                Divider()
                DiscussionComposer(model: model, label: "Message the goal manager", draftKey: managerDraftKey(manager.id), attachments: .goalManager,
                                   working: manager.activeTurn != nil, canSend: model.view.canStartWork(provider: manager.provider), clear: clear,
                                   send: { text in
                                       let about = includesAbout ? about : nil
                                       _ = try await model.messageGoalManager(about?.message(text) ?? text, conversationID: manager.id)
                                   }) { leading }
                    .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .onChange(of: about) { _, _ in includesAbout = true }
            .accessibilityElement(children: .contain).accessibilityIdentifier("goal-manager-panel")
        } else {
            ContentUnavailableView {
                Label("No goal manager", systemImage: "sparkles")
            } description: {
                Text("The goal manager routes requests across projects: it can create projects and goals and set up their lead agents.")
            } actions: {
                Button("Set Up the Goal Manager…") { NSApp.sendAction(Selector(("newManager")), to: nil, from: nil) }
                    .buttonStyle(.borderedProminent).disabled(!model.view.canStartAnyWork)
            }
        }
    }
    @ViewBuilder private var leading: some View {
        if let about, includesAbout {
            HStack(spacing: 4) {
                Text("About").foregroundStyle(theme.secondaryTextColor)
                Text(about.label).lineLimit(1).truncationMode(.tail)
                Button { includesAbout = false } label: { Image(systemName: "xmark").font(.caption2.weight(.semibold)) }
                    .buttonStyle(.borderless).foregroundStyle(theme.secondaryTextColor)
                    .help("Send it without saying which Inbox item it's about").accessibilityLabel("Don't say which item it's about")
            }
            .font(.caption)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6).fill(theme.accentColor.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.accentColor.opacity(0.4)))
            .help("The message starts with a link to this goal and its request")
            .accessibilityElement(children: .contain).accessibilityIdentifier("goal-manager-about")
        } else {
            (Text("To: ").foregroundColor(.secondary) + Text(model.view.managerLabel(conversationID))).lineLimit(1).help(model.view.managerLabel(conversationID))
        }
    }
}

extension WorkspaceView {
    func showsNativeFeed(_ s: Session) -> Bool {
        !s.isNewManagerConversation && !s.isHistoryOnly && s.usesNativeFeed
            && !(s.isHibernated && !isOnFinishedGoal(s))
    }
}

extension EnvironmentValues {
    @Entry var agentPromptBand: String? = nil
    @Entry var agentStrongInk: String? = nil
    @Entry var agentComposerFill: Color? = nil
}

/// A single entry per inspector. Compare the whole theme because file and
/// custom themes can change in place without changing their ID.
@MainActor final class AgentPanelThemeCache {
    struct Palette {
        let theme: WorkspaceTheme
        let composer: String
        let band: String
        let strong: String
    }
    private var last: (source: WorkspaceTheme, increasedContrast: Bool, palette: Palette)?

    func resolve(_ theme: WorkspaceTheme, increasedContrast: Bool) -> Palette {
        if let last, last.source == theme, last.increasedContrast == increasedContrast { return last.palette }
        let (panel, band, strong) = theme.agentPanelPalette(increasedContrast: increasedContrast)
        let fill = theme.isLightAppearance ? WorkspaceTheme.mix(theme.background, panel.background, 0.45)
            : WorkspaceTheme.mix(panel.surface, panel.background, 0.55)
        let palette = Palette(theme: panel, composer: fill, band: band, strong: strong)
        last = (theme, increasedContrast, palette)
        return palette
    }
}

/// Include the title strip in the feed's palette, without changing terminal,
/// new-goal or interactive app views, or replacing the inspector's identity.
struct AgentPanelAppearance: ViewModifier {
    @LiveModel var model: any WorkspaceHost
    let mode: AgentPanelMode
    let managerID: String?
    let theme: WorkspaceTheme
    @Environment(\.workspaceWindow) private var workspace
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var cache = AgentPanelThemeCache()

    private var showsFeed: Bool {
        switch mode {
        case .app, .newGoal: return false
        case .goalManager:
            guard let manager = model.view.goalManager(managerID) ?? model.view.topManager else { return false }
            return model.view.showsNativeFeed(manager)
        case .agent:
            if let remote = model as? RemoteHost {
                guard let goal = remote.ui.selectedGoalID else { return false }
                return remote.ui.shownAgent(inGoal: goal)?.usesNativeFeed == true && remote.hello?.supports(.agyACP) == true
            }
            guard let id = workspace.selectedID(model) else { return false }
            return model.view.derived("showsNativeFeed", id) { view in
                view.session(id).map(view.showsNativeFeed) ?? false
            }
        }
    }

    func body(content: Content) -> some View {
        let palette = showsFeed ? cache.resolve(theme, increasedContrast: contrast == .increased) : nil
        let panel = palette?.theme ?? theme
        content
            .background(panel.backgroundColor)
            .foregroundStyle(panel.textColor, panel.secondaryTextColor, panel.mutedTextColor)
            .environment(\.workspaceTheme, panel)
            .environment(\.agentPromptBand, palette?.band)
            .environment(\.agentStrongInk, palette?.strong)
            .environment(\.agentComposerFill, palette.map { Color(nsColor: NSColor(themeHex: $0.composer)) })
    }
}
