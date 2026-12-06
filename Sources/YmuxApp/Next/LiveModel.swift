import SwiftUI
import Combine
import YmuxCore

/// The host for a main-window view, redrawn on `ViewRefresh` instead of on every
/// change, so agent activity doesn't redraw the window mid-typing (#121). Reading
/// `model` always returns current state; only the redraw is timed.
@propertyWrapper struct LiveModel: DynamicProperty {
    let wrappedValue: any WorkspaceHost
    @ObservedObject private var refresh: ViewRefresh
    init(wrappedValue: any WorkspaceHost) {
        self.wrappedValue = wrappedValue
        _refresh = ObservedObject(wrappedValue: wrappedValue.viewRefresh)
    }
}

/// A host's change notification as an `ObservableObject`, for a view that redraws at
/// once on every change, as one that observed the coordinator itself did.
@MainActor final class HostChanges: ObservableObject {
    let objectWillChange: ObservableObjectPublisher
    init(_ host: any WorkspaceHost) { objectWillChange = host.changes }
    private static var shared: [ObjectIdentifier: HostChanges] = [:]
    static func of(_ host: any WorkspaceHost) -> HostChanges {
        if let changes = shared[ObjectIdentifier(host)] { return changes }
        let changes = HostChanges(host); shared[ObjectIdentifier(host)] = changes; return changes
    }
}

/// The host for a view that redraws on every change (not waiting for typing pauses):
/// the replacement for `@ObservedObject var model: Coordinator` on pages.
@propertyWrapper struct ObservedHost: DynamicProperty {
    let wrappedValue: any WorkspaceHost
    @ObservedObject private var changes: HostChanges
    init(wrappedValue: any WorkspaceHost) {
        self.wrappedValue = wrappedValue
        _changes = ObservedObject(wrappedValue: HostChanges.of(wrappedValue))
    }
}
