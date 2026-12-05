import AppKit
import CoreGraphics
import Foundation
import VelaShotCore

/// Bridges AppKit `NSEvent` / `CGEvent` provenance fields into pure-Foundation
/// `OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(_:)` so VelaShot ignores
/// synthetic `⌘C` probes injected by external drag-selection utilities (such as VelaTap,
/// PopClip, Bob, or Easydict) without ever affecting physical keyboard shortcuts or tests.
enum SyntheticKeyEventFilter {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let ansiCKeyCode: UInt16 = 8
    private static let currentProcessID: Int64 = Int64(ProcessInfo.processInfo.processIdentifier)

    @MainActor
    static func shouldSwallow(
        event: NSEvent,
        lastPointerUpUptime: TimeInterval?
    ) -> Bool {
        guard event.type == .keyDown, let cgEvent = event.cgEvent else {
            return false
        }

        let mods = event.modifierFlags.intersection(relevantModifiers)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let isPlainCommandCopy = (mods == .command) && (chars == "c" || event.keyCode == ansiCKeyCode)

        let elapsed: Double?
        if let lastPointerUpUptime {
            let delta = ProcessInfo.processInfo.systemUptime - lastPointerUpUptime
            elapsed = delta >= 0 ? delta : nil
        } else {
            elapsed = nil
        }

        let provenance = KeyboardEventProvenance(
            sourceProcessID: cgEvent.getIntegerValueField(.eventSourceUnixProcessID),
            sourceStateID: cgEvent.getIntegerValueField(.eventSourceStateID),
            sourceUserData: cgEvent.getIntegerValueField(.eventSourceUserData),
            currentProcessID: currentProcessID,
            isPlainCommandCopy: isPlainCommandCopy,
            secondsSinceLastPointerUp: elapsed
        )
        return OverlayInteractionPolicy.shouldIgnoreSyntheticKeyboardEvent(provenance)
    }

    @MainActor
    static func isCurrentAppEventSynthetic(lastPointerUpUptime: TimeInterval?) -> Bool {
        guard let current = NSApp.currentEvent else { return false }
        return shouldSwallow(event: current, lastPointerUpUptime: lastPointerUpUptime)
    }
}
