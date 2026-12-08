import Carbon
import Foundation

struct HotkeyCombo: Codable, Equatable, Hashable {
    var keyCode: UInt32
    var modifiers: UInt32

    /// Default: Option + Command + K
    static let defaultCleanup = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_K),
        modifiers: UInt32(optionKey | cmdKey)
    )

    /// Default: Option + Command + A (Interactive area/window screenshot)
    static let defaultAreaScreenshot = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_A),
        modifiers: UInt32(optionKey | cmdKey)
    )

    /// Default: Option + Command + S (Silent instant full-screen snapshot)
    static let defaultFullScreenshot = HotkeyCombo(
        keyCode: UInt32(kVK_ANSI_S),
        modifiers: UInt32(optionKey | cmdKey)
    )

    static let presets: [(label: String, combo: HotkeyCombo)] = [
        ("⌥⌘K", HotkeyCombo(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(optionKey | cmdKey))),
        ("⌥⌘Q", HotkeyCombo(keyCode: UInt32(kVK_ANSI_Q), modifiers: UInt32(optionKey | cmdKey))),
        ("⌃⌥⌘C", HotkeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(controlKey | optionKey | cmdKey))),
        ("⇧⌘K", HotkeyCombo(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(shiftKey | cmdKey))),
        ("⌥⌘W", HotkeyCombo(keyCode: UInt32(kVK_ANSI_W), modifiers: UInt32(optionKey | cmdKey)))
    ]

    static let areaScreenshotPresets: [(label: String, combo: HotkeyCombo)] = [
        ("⌥⌘A", HotkeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey | cmdKey))),
        ("⇧⌘A", HotkeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(shiftKey | cmdKey))),
        ("⌃⌥A", HotkeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey))),
        ("⌥⌘X", HotkeyCombo(keyCode: UInt32(kVK_ANSI_X), modifiers: UInt32(optionKey | cmdKey)))
    ]

    static let fullScreenshotPresets: [(label: String, combo: HotkeyCombo)] = [
        ("⌥⌘S", HotkeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(optionKey | cmdKey))),
        ("⇧⌘S", HotkeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(shiftKey | cmdKey))),
        ("⌃⌥S", HotkeyCombo(keyCode: UInt32(kVK_ANSI_S), modifiers: UInt32(controlKey | optionKey))),
        ("⌥⌘D", HotkeyCombo(keyCode: UInt32(kVK_ANSI_D), modifiers: UInt32(optionKey | cmdKey)))
    ]

    var displayString: String {
        var result = ""
        if modifiers & UInt32(controlKey) != 0 { result += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { result += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { result += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { result += "⌘" }
        result += Self.keyName(for: keyCode)
        return result
    }

    private static func keyName(for keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        default: return "Key(\(keyCode))"
        }
    }
}

/// Registers system-wide Carbon hotkeys (0% idle CPU, 0 Accessibility permissions required).
final class GlobalHotkeyService {
    enum Slot: UInt32 {
        case cleanup = 1
        case areaScreenshot = 2
        case fullScreenshot = 3
    }

    private struct RegisteredSlot {
        let ref: EventHotKeyRef
        let handler: () -> Void
    }

    private var slots: [UInt32: RegisteredSlot] = [:]
    private var eventHandlerRef: EventHandlerRef?

    private static let hotKeySignature: OSType = 0x434C5154 // 'CLQT'

    deinit {
        unregisterAll()
    }

    /// Backwards-compatible single-slot registration for memory cleanup.
    func register(combo: HotkeyCombo, onTrigger: @escaping () -> Void) {
        register(slot: .cleanup, combo: combo, onTrigger: onTrigger)
    }

    func unregister() {
        unregister(slot: .cleanup)
    }

    func register(slot: Slot, combo: HotkeyCombo, onTrigger: @escaping () -> Void) {
        unregister(slot: slot)
        ensureEventHandlerInstalled()
        guard eventHandlerRef != nil else { return }

        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: slot.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            slots[slot.rawValue] = RegisteredSlot(ref: ref, handler: onTrigger)
        }
    }

    func unregister(slot: Slot) {
        if let existing = slots.removeValue(forKey: slot.rawValue) {
            UnregisterEventHotKey(existing.ref)
        }
        if slots.isEmpty, let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    func unregisterAll() {
        for (_, entry) in slots {
            UnregisterEventHotKey(entry.ref)
        }
        slots.removeAll()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func ensureEventHandlerInstalled() {
        guard eventHandlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == GlobalHotkeyService.hotKeySignature else {
                    return noErr
                }
                let service = Unmanaged<GlobalHotkeyService>.fromOpaque(userData).takeUnretainedValue()
                let matchedID = hotKeyID.id
                DispatchQueue.main.async {
                    service.slots[matchedID]?.handler()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        if installStatus != noErr {
            eventHandlerRef = nil
        }
    }
}
