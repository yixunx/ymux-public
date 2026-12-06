import SwiftUI
import AppKit
import Carbon.HIToolbox
import YmuxCore

/// Registers the system-wide hotkey (#139) with Carbon, like xmux: pressing it
/// from another app brings ymux forward; pressing it with ymux in front hides it.
/// No Accessibility permission is involved.
@MainActor final class GlobalHotkeyController: ObservableObject {
    static let shared = GlobalHotkeyController()
    /// Why the hotkey isn't active (another app holds it), for Settings.
    @Published private(set) var failure: String?
    /// Set while Settings records a new shortcut, so the old one doesn't fire.
    var recording = false { didSet { apply(current) } }
    var onPress: () -> Void = {}
    private var current: GlobalHotkey = .default
    private var ref: EventHotKeyRef?
    private var registered: GlobalHotkey?
    private var handler: EventHandlerRef?
    private static let signature: OSType = 0x594D_484B // "YMHK"

    func apply(_ hotkey: GlobalHotkey) {
        current = hotkey
        let wanted = hotkey.enabled && !recording && hotkey.problem == nil ? hotkey : nil
        guard wanted != registered || (wanted != nil && ref == nil) else { return }
        unregister()
        guard let wanted else { failure = nil; return }
        installHandler()
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(wanted.keyCode), wanted.carbonModifiers, EventHotKeyID(signature: Self.signature, id: 1),
                                         GetApplicationEventTarget(), 0, &newRef)
        if status == noErr, let newRef { ref = newRef; registered = wanted; failure = nil }
        else { failure = status == eventHotKeyExistsErr ? "\(wanted.display) is already used by another app. Choose another shortcut." : "macOS didn't accept \(wanted.display) (error \(status))." }
    }

    private func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil; registered = nil
    }

    private func installHandler() {
        guard handler == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, id.signature == GlobalHotkeyController.signature else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { MainActor.assumeIsolated { let c = GlobalHotkeyController.shared; if c.registered != nil { c.onPress() } } }
            return noErr
        }, 1, &type, nil, &handler)
    }
}

/// Settings › General › Global hotkey: a switch and a shortcut recorder.
struct GlobalHotkeySettings: View {
    @ObservedObject var model: Coordinator
    @ObservedObject private var controller = GlobalHotkeyController.shared
    @State private var recording = false
    @State private var monitor: Any?
    @State private var problem: String?
    private var hotkey: GlobalHotkey { model.state.settings.hotkey }
    var body: some View {
        Toggle("Bring ymux to the front from any app", isOn: Binding(get: { hotkey.enabled }, set: { var key = hotkey; key.enabled = $0; save(key) }))
        LabeledContent("Shortcut") {
            HStack {
                if recording { Text("Type a shortcut… (Esc cancels)").foregroundStyle(.secondary) }
                else { Text(hotkey.display).font(.body.monospaced()) }
                Button(recording ? "Cancel" : "Record Shortcut") { recording ? stop() : start() }
            }
        }
        if let message = problem ?? (hotkey.enabled ? controller.failure : nil) {
            Text(message).font(.callout).foregroundStyle(.orange)
        }
        EmptyView().onDisappear { stop() }
    }
    private func save(_ key: GlobalHotkey) {
        model.state.settings.globalHotkey = key; model.saveUI()
        GlobalHotkeyController.shared.apply(key)
    }
    private func start() {
        problem = nil; recording = true; GlobalHotkeyController.shared.recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 53, flags.intersection([.command, .option, .control, .shift]).isEmpty { stop(); return nil }
            let key = GlobalHotkey(enabled: true, keyCode: event.keyCode, key: GlobalHotkey.keyName(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers ?? ""),
                                   command: flags.contains(.command), option: flags.contains(.option), control: flags.contains(.control), shift: flags.contains(.shift))
            if let reason = key.problem { problem = reason } else { stop(); save(key) }
            return nil
        }
    }
    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil; recording = false; GlobalHotkeyController.shared.recording = false
    }
}
