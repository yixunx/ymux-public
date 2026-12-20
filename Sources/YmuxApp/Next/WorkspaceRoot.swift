import SwiftUI
import AppKit
import YmuxCore

/// Hosts the goal-centred workspace and gives the window matching chrome.
struct WorkspaceRoot: View {
    @ObservedObject var workspace: WorkspaceWindow
    /// The app's window root holds its one host. Its body redraws when the settings it
    /// reads change (`ViewTracking`), not on every change.
    let model: Coordinator
    private var workspaceView: WorkspaceView { model.view }
    @ObservedObject var terminals: TerminalPool
    let update: AppUpdateMonitor
    var body: some View {
        NextWorkspaceView(commands: workspace.commands, workspace: workspace, model: model, terminals: terminals, inbox: workspace.commands.inbox)
        .safeAreaInset(edge: .bottom, spacing: 0) { VStack(spacing: 0) { ProjectsFolderBanner(model: model); AppUpdateBanner(monitor: update) } }
        // Native controls and system text colors follow the theme's lightness (#213).
        .preferredColorScheme(workspaceView.state.settings.workspaceTheme.colorScheme)
        .environment(\.workspaceTheme, workspaceView.state.settings.workspaceTheme)
        .environment(\.workspaceWindow, workspace)
        .onChange(of: workspaceView.state.settings.terminalTextSize) { _, _ in
            TerminalRuntime.shared.applyAppearance(workspaceView.state.settings); model.saveUI()
        }
        .onChange(of: workspaceView.state.settings.discussionTextSize) { _, _ in model.saveUI() }
        .background(WindowChrome(background: NSColor(themeHex: workspaceView.state.settings.workspaceTheme.background), appearance: workspaceView.state.settings.workspaceTheme.appearance))
    }
}

struct WindowChrome: NSViewRepresentable {
    let background: NSColor
    let appearance: NSAppearance?
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            // Leave titleVisibility as set by openWorkspace. WorkspaceTitle already draws the title.
            window.toolbarStyle = .unified
            window.styleMask.insert(.fullSizeContentView)
            window.appearance = appearance
            window.backgroundColor = background
            // Let the theme background show through the toolbar instead of the system material.
            window.titlebarAppearsTransparent = true
        }
    }
}
