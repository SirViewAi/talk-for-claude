import Carbon.HIToolbox

/// A key that works anywhere on the Mac. It needs no permission, and it's still heard while a password field
/// has the focus, when macOS hides all other keys from everyone.
final class HotKey {
    /// Control + Option + Space: hold it and speak.
    static func talk() -> HotKey { HotKey(kVK_Space, controlKey | optionKey, id: 1) }
    /// Escape, for the moments in which `UserInput` can't see it. Other apps don't get it meanwhile.
    static func escape() -> HotKey { HotKey(kVK_Escape, 0, id: 2) }

    /// When we last pressed Escape ourselves. That one isn't meant for us.
    static var ownEscape: ContinuousClock.Instant?

    var onChange: ((_ isDown: Bool) -> Void)?

    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            if isOn { register() } else if let key { UnregisterEventHotKey(key) }
            if !isOn { key = nil }
        }
    }

    private let code: UInt32
    private let modifiers: UInt32
    private let id: UInt32
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?

    private init(_ code: Int, _ modifiers: Int, id: UInt32) {
        (self.code, self.modifiers, self.id) = (UInt32(code), UInt32(modifiers), id)
    }

    private func register() {
        if handler == nil {
            var events = [kEventHotKeyPressed, kEventHotKeyReleased].map { EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0)) }
            let callback: EventHandlerUPP = { _, event, context in
                var pressed = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                let (id, isDown) = (pressed.id, GetEventKind(event) == UInt32(kEventHotKeyPressed))
                guard let context else { return OSStatus(eventNotHandledErr) }
                // Carbon delivers hot keys on the main run loop.
                return MainActor.assumeIsolated {
                    let this = Unmanaged<HotKey>.fromOpaque(context).takeUnretainedValue()
                    guard this.id == id else { return OSStatus(eventNotHandledErr) }
                    this.onChange?(isDown)
                    return noErr
                }
            }
            InstallEventHandler(GetApplicationEventTarget(), callback, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        RegisterEventHotKey(code, modifiers, EventHotKeyID(signature: 0x4A52_5653, id: id), GetApplicationEventTarget(), 0, &key)
    }
}
