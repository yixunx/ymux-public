import SwiftUI
import Combine
import YmuxCore

/// The host for a main-window view. The view redraws when what its body read of the
/// host's `view` changes (`ViewTracking`, through Swift Observation), not on every change,
/// so agent activity elsewhere doesn't redraw it while you type (#121). It also follows
/// this app's client state for the host (`model.ui`: the selection, navigation requests),
/// which bodies read directly. Reading `model` always returns current state.
@propertyWrapper struct LiveModel: DynamicProperty {
    let wrappedValue: any WorkspaceHost
    @ObservedObject private var ui: WorkspaceUIState
    init(wrappedValue: any WorkspaceHost) {
        self.wrappedValue = wrappedValue
        _ui = ObservedObject(wrappedValue: wrappedValue.ui)
    }
}
