@testable import YmuxCore

/// The client state a window would have for this coordinator, created on first use, as
/// the app's `AppClient` does. Its listener only hears events after it exists, so a test
/// touches `ui` before the action whose selection it checks.
@MainActor private var testClients: [ObjectIdentifier: (model: Weak, ui: WorkspaceUIState)] = [:]
private final class Weak { weak var model: Coordinator?; init(_ model: Coordinator) { self.model = model } }
@MainActor extension Coordinator {
    var ui: WorkspaceUIState {
        if let entry = testClients[ObjectIdentifier(self)], entry.model.model === self { return entry.ui }
        testClients = testClients.filter { $0.value.model.model != nil }
        let ui = WorkspaceUIState(model: self)
        testClients[ObjectIdentifier(self)] = (Weak(self), ui)
        return ui
    }
}
