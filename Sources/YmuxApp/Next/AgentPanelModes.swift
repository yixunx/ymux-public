import SwiftUI
import YmuxCore

/// What the agent panel shows beside the page (#398): the page's agent, as always, or the goal
/// manager, so you can talk to it without leaving the page (or the Inbox item). The page stays
/// what it is, so an Inbox item on it isn't paused (#388).
enum AgentPanelMode: Equatable { case agent, goalManager, newGoal }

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
