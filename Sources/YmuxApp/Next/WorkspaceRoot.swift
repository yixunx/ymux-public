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
    /// In the update itself once the view has a window, so the system appearance (controls, scroll
    /// bars, system text colors) changes with the theme's colors and discussion (#496). A later
    /// turn could also run after a newer update and put back an older theme's appearance.
    func updateNSView(_ view: NSView, context: Context) {
        if let window = view.window { configure(window) } else { DispatchQueue.main.async { view.window.map(configure) } }
    }
    private func configure(_ window: NSWindow) {
        // Leave titleVisibility as set by openWorkspace. WorkspaceTitle already draws the title.
        if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
        if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
        if window.appearance?.name != appearance?.name { window.appearance = appearance }
        if window.backgroundColor != background { window.backgroundColor = background }
        // Let the theme background show through the toolbar instead of the system material.
        if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
    }
}
