import SwiftUI
import YmuxPairing
import YmuxProtocol

@main struct YmuxPhoneApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.pairing == nil { PairingView(model: model) } else { HomeView(model: model) }
            }
            .onOpenURL { url in
                if let pairing = HostPairing(link: url) { model.pair(pairing) }
                else { _ = model.openTrigger(url) }
            }
            // A trigger link in a request or post opens its card here, without leaving the app.
            .environment(\.openURL, OpenURLAction { url in model.openTrigger(url) ? .handled : .systemAction })
            .onChange(of: phase, initial: true) { _, now in
                switch now {
                case .active: model.becameActive()
                case .background: model.enteredBackground()
                default: break
                }
            }
        }
    }
}
