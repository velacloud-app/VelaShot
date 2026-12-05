import Foundation
import ServiceManagement

/// Thin `SMAppService.mainApp` wrapper for macOS Login Item registration.
/// Reports structured outcomes so Settings UI can distinguish approval-pending states and
/// unbundled development binaries cleanly.
@MainActor
public final class LaunchAtLoginManager {
    public enum RegistrationOutcome: Equatable, Sendable {
        case enabled
        case disabled
        case requiresApproval
        case unavailableInDevBinary
        case failed(String)
    }

    public init() {}

    /// Returns `true` only when running from an assembled `.app` bundle.
    public var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    /// Current `SMAppService.Status`, or `.notFound` when running unbundled.
    public var status: SMAppService.Status {
        guard isBundledApp else { return .notFound }
        return SMAppService.mainApp.status
    }

    public var isEnabled: Bool {
        guard isBundledApp else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    public var requiresApproval: Bool {
        guard isBundledApp else { return false }
        return SMAppService.mainApp.status == .requiresApproval
    }

    /// Opens macOS System Settings directly to General → Login Items & Extensions.
    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Registers or unregisters VelaShot as a macOS login item and returns a structured outcome.
    @discardableResult
    public func setEnabled(_ enabled: Bool) -> RegistrationOutcome {
        guard isBundledApp else {
            return .unavailableInDevBinary
        }

        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                let current = SMAppService.mainApp.status
                if current == .enabled || current == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
            switch SMAppService.mainApp.status {
            case .enabled:
                return .enabled
            case .requiresApproval:
                return .requiresApproval
            default:
                return .disabled
            }
        } catch {
            if enabled && SMAppService.mainApp.status == .requiresApproval {
                return .requiresApproval
            }
            return .failed(error.localizedDescription)
        }
    }
}
