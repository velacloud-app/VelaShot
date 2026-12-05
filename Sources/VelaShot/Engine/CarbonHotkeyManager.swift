import AppKit
import Carbon
import Foundation
import VelaShotCore

/// Distinct global hotkey actions managed by `CarbonHotkeyManager`.
public enum VelaShotHotkeyAction: UInt32, CaseIterable, Hashable, Sendable {
    case areaCapture = 1
    case pin = 2
    case scrollCapture = 3
    case ocr = 4
    case toggleMouseThrough = 5
}

/// Registers and manages all 5 VelaShot global macOS hotkeys via Carbon `RegisterEventHotKey`.
/// Requires zero Accessibility or Input Monitoring permissions and supports live re-registration.
@MainActor
public final class CarbonHotkeyManager {
    public var onHotkeyTriggered: ((VelaShotHotkeyAction) -> Void)?

    public private(set) var registeredConfigs: [VelaShotHotkeyAction: HotkeyConfig] = [:]
    public private(set) var registrationStatuses: [VelaShotHotkeyAction: OSStatus] = [:]

    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var hotKeyRefs: [VelaShotHotkeyAction: EventHotKeyRef] = [:]

    /// Four-character signature `'VSHT'` (`0x56534854`).
    private nonisolated static let hotKeySignature: OSType = 0x5653_4854

    public init() {}

    deinit {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    /// Unregisters all hotkeys, removes the Carbon application event handler, and clears callbacks.
    public func tearDown() {
        unregisterAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        onHotkeyTriggered = nil
    }

    public func isRegistered(_ action: VelaShotHotkeyAction) -> Bool {
        hotKeyRefs[action] != nil && registrationStatuses[action] == noErr
    }

    public var conflictedActions: Set<VelaShotHotkeyAction> {
        Set(VelaShotHotkeyAction.allCases.filter { action in
            if let status = registrationStatuses[action] {
                return status != noErr
            }
            return false
        })
    }

    /// Re-registers all 5 VelaShot hotkeys cleanly from `ShotConfig`.
    @discardableResult
    public func registerAll(from config: ShotConfig) -> [VelaShotHotkeyAction: Bool] {
        unregisterAll()
        var results: [VelaShotHotkeyAction: Bool] = [:]
        results[.areaCapture] = register(config.areaCaptureHotkey, for: .areaCapture)
        results[.pin] = register(config.pinHotkey, for: .pin)
        results[.scrollCapture] = register(config.scrollCaptureHotkey, for: .scrollCapture)
        results[.ocr] = register(config.ocrHotkey, for: .ocr)
        results[.toggleMouseThrough] = register(config.toggleMouseThroughHotkey, for: .toggleMouseThrough)
        return results
    }

    @discardableResult
    public func register(_ config: HotkeyConfig, for action: VelaShotHotkeyAction) -> Bool {
        unregister(action)

        guard installEventHandlerIfNeeded() else {
            registrationStatuses[action] = OSStatus(eventInternalErr)
            return false
        }

        let hotKeyID = EventHotKeyID(signature: Self.hotKeySignature, id: action.rawValue)
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            config.keyCode,
            config.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &newRef
        )
        registrationStatuses[action] = status

        guard status == noErr, let newRef else {
            return false
        }

        hotKeyRefs[action] = newRef
        registeredConfigs[action] = config
        return true
    }

    public func unregister(_ action: VelaShotHotkeyAction) {
        if let ref = hotKeyRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(ref)
        }
        registeredConfigs.removeValue(forKey: action)
    }

    public func unregisterAll() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        registeredConfigs.removeAll()
        registrationStatuses.removeAll()
    }

    // MARK: - Formatting & Key Helpers

    public nonisolated static func isFunctionKey(_ keyCode: UInt32) -> Bool {
        switch Int(keyCode) {
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
             kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
             kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19:
            return true
        default:
            return false
        }
    }

    public nonisolated static func formatHotkey(
        keyCode: UInt32,
        cocoaModifiers: NSEvent.ModifierFlags
    ) -> HotkeyConfig {
        let flags = cocoaModifiers.intersection([.command, .option, .control, .shift])
        let carbonMods = carbonModifiers(from: flags)
        let label = displayLabel(keyCode: keyCode, cocoaModifiers: flags)
        return HotkeyConfig(keyCode: keyCode, modifiers: carbonMods, displayLabel: label)
    }

    public nonisolated static func carbonModifiers(from cocoaModifiers: NSEvent.ModifierFlags) -> UInt32 {
        let flags = cocoaModifiers.intersection([.command, .option, .control, .shift])
        var carbon: UInt32 = 0
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.option)  { carbon |= UInt32(optionKey) }
        if flags.contains(.shift)   { carbon |= UInt32(shiftKey) }
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        return carbon
    }

    public nonisolated static func keyName(for keyCode: UInt32) -> String {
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
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Grave: return "`"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        default:
            return "Key(\(keyCode))"
        }
    }

    private nonisolated static func displayLabel(
        keyCode: UInt32,
        cocoaModifiers: NSEvent.ModifierFlags
    ) -> String {
        var modifiers = ""
        if cocoaModifiers.contains(.control) { modifiers.append("⌃") }
        if cocoaModifiers.contains(.shift)   { modifiers.append("⇧") }
        if cocoaModifiers.contains(.option)  { modifiers.append("⌥") }
        if cocoaModifiers.contains(.command) { modifiers.append("⌘") }

        let key = keyName(for: keyCode)
        if modifiers.isEmpty { return key }
        if key == "Space" { return "\(modifiers) \(key)" }
        return "\(modifiers)\(key)"
    }

    // MARK: - Carbon Event Plumbing

    private func installEventHandlerIfNeeded() -> Bool {
        if eventHandlerRef != nil {
            return true
        }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                return CarbonHotkeyManager.handleCarbonEvent(eventRef, userData: userData)
            },
            1,
            &eventType,
            userData,
            &handlerRef
        )

        guard status == noErr, let handlerRef else {
            return false
        }

        eventHandlerRef = handlerRef
        return true
    }

    private nonisolated static func handleCarbonEvent(
        _ eventRef: EventRef,
        userData: UnsafeMutableRawPointer
    ) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            eventRef,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )

        guard status == noErr,
              hotKeyID.signature == Self.hotKeySignature,
              let action = VelaShotHotkeyAction(rawValue: hotKeyID.id)
        else {
            return OSStatus(eventNotHandledErr)
        }

        let manager = Unmanaged<CarbonHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
        DispatchQueue.main.async { [weak manager] in
            MainActor.assumeIsolated {
                manager?.onHotkeyTriggered?(action)
            }
        }
        return noErr
    }
}
