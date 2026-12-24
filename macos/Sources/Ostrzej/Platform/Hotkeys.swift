import Carbon.HIToolbox

/// Skróty działające w całym systemie (Carbon), bez zgody na „Dostępność”.
final class Hotkeys {
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false
    private var refs: [EventHotKeyRef] = []

    /// Rejestruje Ctrl + Shift + klawisz. Zwraca fałsz, gdy system odmówi.
    /// macOS nie mówi, że ten sam skrót ma już inny program: wtedy reagują oba.
    func register(id: UInt32, key: Int, _ action: @escaping () -> Void) -> Bool {
        if !Hotkeys.installed {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var hk = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &hk)
                Hotkeys.handlers[hk.id]?()
                return noErr
            }, 1, &spec, nil, nil)
            Hotkeys.installed = true
        }
        var ref: EventHotKeyRef?
        let hk = EventHotKeyID(signature: 0x4F53_5A4A /* 'OSZJ' */, id: id)
        guard RegisterEventHotKey(UInt32(key), UInt32(controlKey | shiftKey), hk, GetApplicationEventTarget(), 0, &ref) == noErr, let ref else { return false }
        refs.append(ref)
        Hotkeys.handlers[id] = action
        return true
    }

    deinit { refs.forEach { UnregisterEventHotKey($0) } }
}
