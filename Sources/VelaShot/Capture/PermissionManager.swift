import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Foundation
import VelaShotCore

/// Manages macOS Screen Recording (required) and Accessibility (optional enhancement) TCC permissions.
@MainActor
public final class PermissionManager: ObservableObject {
    @Published public private(set) var hasScreenRecording: Bool
    @Published public private(set) var hasAccessibility: Bool

    private let logger: MemoryLogRing?
    nonisolated(unsafe) private var activeObserver: NSObjectProtocol?

    private static let screenRecordingSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    )
    private static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )

    public init(logger: MemoryLogRing? = nil) {
        self.logger = logger
        self.hasScreenRecording = CGPreflightScreenCaptureAccess()
        self.hasAccessibility = AXIsProcessTrusted()

        // Event-driven refresh whenever the app regains focus (e.g. returning from System Settings).
        // Zero idle CPU polling.
        self.activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatus()
            }
        }
    }

    deinit {
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Re-checks current macOS Screen Recording and Accessibility authorization status.
    public func refreshStatus() {
        let screenGranted = CGPreflightScreenCaptureAccess()
        let axGranted = AXIsProcessTrusted()

        if hasScreenRecording != screenGranted {
            hasScreenRecording = screenGranted
            logger?.info("Screen Recording permission status changed: granted=\(screenGranted)", category: "permissions")
        }
        if hasAccessibility != axGranted {
            hasAccessibility = axGranted
            logger?.info("Accessibility permission status changed: granted=\(axGranted)", category: "permissions")
        }
    }

    /// Triggers the macOS Screen Recording authorization prompt and refreshes state.
    public func requestScreenRecordingPrompt() {
        logger?.info("Requesting Screen Recording permission prompt", category: "permissions")
        _ = CGRequestScreenCaptureAccess()
        refreshStatus()
    }

    /// Triggers the macOS Accessibility trust prompt and refreshes state.
    public func requestAccessibilityPrompt() {
        logger?.info("Requesting Accessibility permission prompt", category: "permissions")
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshStatus()
    }

    /// Opens System Settings directly to Privacy & Security -> Screen & System Audio Recording.
    public func openScreenRecordingSettings() {
        guard let url = Self.screenRecordingSettingsURL else { return }
        logger?.info("Opening Screen Recording privacy pane in System Settings", category: "permissions")
        NSWorkspace.shared.open(url)
    }

    /// Opens System Settings directly to Privacy & Security -> Accessibility.
    public func openAccessibilitySettings() {
        guard let url = Self.accessibilitySettingsURL else { return }
        logger?.info("Opening Accessibility privacy pane in System Settings", category: "permissions")
        NSWorkspace.shared.open(url)
    }

    /// Convenience check that refreshes status and requests Screen Recording access once if missing.
    @discardableResult
    public func ensureScreenRecordingOrPrompt() -> Bool {
        refreshStatus()
        if hasScreenRecording {
            return true
        }
        requestScreenRecordingPrompt()
        return hasScreenRecording
    }
}
