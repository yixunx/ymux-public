import YmuxCore

/// This app's own client state for the host it shows: its selection (the active
/// window's, #166), navigation requests and what it reports viewing (docs/architecture.md,
/// "Client state"). The app owns it, not the host; `model.ui` finds it.
@MainActor enum AppClient {
    private static var states: [ObjectIdentifier: WorkspaceUIState] = [:]
    static func ui(for host: any WorkspaceHost) -> WorkspaceUIState {
        if let ui = states[ObjectIdentifier(host)] { return ui }  // the app's one host lives as long as the app
        let ui = WorkspaceUIState(model: host)
        // Views redraw for its changes on the same schedule as for the host's (#121).
        host.viewRefresh.follow(ui)
        states[ObjectIdentifier(host)] = ui
        return ui
    }
}

@MainActor extension WorkspaceHost {
    /// This app's client state for this host (`AppClient`).
    var ui: WorkspaceUIState { AppClient.ui(for: self) }
}
