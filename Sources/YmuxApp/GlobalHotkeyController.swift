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
    /// Set while Settings records or searches for a shortcut, so pressing this one doesn't fire it.
    var recording = false { didSet { if recording != oldValue { apply(current) } } }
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
