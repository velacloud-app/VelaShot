import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import VelaShotCore

/// Semantic tone for lightweight VelaShot HUD toast notifications.
public enum ToastStyle: Equatable, Sendable {
    case success
    case info
    case warning
    case error
}

/// Request token for presenting or jumping to a specific step of VelaShot's interactive Spotlight Tour.
public struct OperationGuideLaunchRequest: Equatable, Sendable {
    public let id: UUID
    public let stepID: String?

    public init(id: UUID = UUID(), stepID: String? = nil) {
        self.id = id
        self.stepID = stepID
    }
}

/// Central `@MainActor` orchestrator wiring VelaShot's configuration, hotkeys, permissions,
/// screen capture, scrolling stitcher, overlay, standalone editor, floating pins, offline OCR,
/// `velashot://` deep-link routes, lightweight HUD toast feedback, and VelaCloud auto-updater.
@MainActor
public final class AppCoordinator: ObservableObject {
    public static let fallbackVersion = "0.3.0"
    public static let fallbackBuild = 11

    // MARK: - Published UI State

    @Published public private(set) var config: ShotConfig
    @Published public var selectedSettingsTab: SettingsTab = .general
    @Published public var pendingGuideRequest: OperationGuideLaunchRequest? = nil
    @Published public private(set) var conflictedHotkeys: Set<VelaShotHotkeyAction> = []
    @Published public private(set) var hasLastSelection: Bool = false

    // MARK: - Version Metadata

    public let appVersionString: String
    public let appBuildNumber: Int
    public let currentSemanticVersion: SemanticVersion

    // MARK: - Owned Subsystems

    public let logRing: MemoryLogRing
    public let configStore: ConfigStore
    public let permissionManager: PermissionManager
    public let hotkeyManager: CarbonHotkeyManager
    public let launchAtLoginManager: LaunchAtLoginManager
    public let captureService: ScreenCaptureService
    public let scrollingController: ScrollingCaptureController
    public let overlayController: CaptureOverlayController
    public let editorController: EditorWindowController
    public let pinManager: PinManager
    public let updateManager: UpdateManager

    /// Callback wired by `VelaShotAppDelegate` to present the Settings window on demand.
    public var onRequestShowSettings: ((SettingsTab?) -> Void)?

    /// Callback wired by `VelaShotAppDelegate` to open Settings and start the interactive Spotlight Tour.
    public var onRequestShowOperationGuide: ((String?) -> Void)?

    /// Callback wired by `VelaShotAppDelegate` to keep `.regular` activation policy while Editor is open.
    public var onEditorWindowDidOpen: (() -> Void)?

    private let toastHUD = ToastHUDController()
    private var lastSelectionRect: DisplayGlobalRect?
    private var captureTask: Task<Void, Never>?
    private var lastCaptureTriggerUptime: TimeInterval = 0
    private var hasStarted = false
    private var hasTornDown = false

    // MARK: - Initialization

    public init(
        configStore: ConfigStore = ConfigStore(),
        logRing: MemoryLogRing = MemoryLogRing()
    ) {
        self.configStore = configStore
        self.logRing = logRing

        // Prefer Bundle.main.infoDictionary, falling back to version.json baseline.
        let infoDict = Bundle.main.infoDictionary ?? [:]
        let rawVersion = (infoDict["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedVersion = (rawVersion?.isEmpty == false) ? rawVersion! : Self.fallbackVersion

        let resolvedBuild: Int
        if let rawBuildStr = infoDict["CFBundleVersion"] as? String,
           let parsed = Int(rawBuildStr.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0
        {
            resolvedBuild = parsed
        } else if let rawBuildInt = infoDict["CFBundleVersion"] as? Int, rawBuildInt > 0 {
            resolvedBuild = rawBuildInt
        } else {
            resolvedBuild = Self.fallbackBuild
        }

        self.appVersionString = resolvedVersion
        self.appBuildNumber = resolvedBuild
        self.currentSemanticVersion = SemanticVersion(string: resolvedVersion)
            ?? SemanticVersion(major: 0, minor: 2, patch: 0)

        let loadResult = configStore.loadWithStatus()
        var initialConfig = loadResult.config
        if loadResult.didFallbackFromCorruptFile {
            logRing.warning("Corrupt config.json backed up; restored default ShotConfig", category: "config")
        }

        L10n.setLanguageOverride(initialConfig.languageOverride)

        let loginManager = LaunchAtLoginManager()
        if loginManager.isBundledApp {
            initialConfig.launchAtLogin = loginManager.isEnabled
        }

        self.config = initialConfig
        self.launchAtLoginManager = loginManager
        self.permissionManager = PermissionManager(logger: logRing)
        self.hotkeyManager = CarbonHotkeyManager()
        self.captureService = ScreenCaptureService(logger: logRing)
        self.scrollingController = ScrollingCaptureController(logger: logRing)
        self.overlayController = CaptureOverlayController()
        self.editorController = EditorWindowController()
        self.pinManager = PinManager(config: initialConfig, logger: logRing)

        // Temporary box to break init cycle for `UpdateManager`'s `configProvider`.
        let configBox = ConfigBox(initialConfig)
        let semVer = self.currentSemanticVersion
        let buildNum = self.appBuildNumber
        self.updateManager = UpdateManager(
            logRing: logRing,
            configProvider: { configBox.value },
            currentVersionProvider: { semVer },
            currentBuildProvider: { buildNum }
        )
        self.configBox = configBox

        wireSubsystems()
    }

    private let configBox: ConfigBox

    // MARK: - Lifecycle

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true
        hasTornDown = false

        permissionManager.refreshStatus()
        registerHotkeys()
        updateManager.start()
        logRing.info("VelaShot started (v\(appVersionString) build \(appBuildNumber))", category: "app")
    }

    /// Clean, idempotent termination teardown invoked both on normal quit and updater relaunch handoff.
    public func performDirectTerminationTeardown() {
        guard !hasTornDown else { return }
        hasTornDown = true

        captureTask?.cancel()
        captureTask = nil
        ExportService.flushPendingClipboardBeforeTermination()
        overlayController.teardownAndPurgePool()
        scrollingController.cancel()
        editorController.close()
        pinManager.closeAllPins()
        hotkeyManager.tearDown()
        updateManager.stop()
        toastHUD.dismiss()
        logRing.info("VelaShot teardown completed", category: "app")
    }

    /// Cleanly relaunches the running `.app` bundle (for example after granting Screen Recording permission).
    public func relaunchApplication() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension.lowercased() == "app" else {
            showToast(
                L10n.pick(
                    zh: "当前为开发二进制运行，请手动重新启动 VelaShot。",
                    en: "Running from a dev binary — please relaunch VelaShot manually.",
                    languageOverride: config.languageOverride
                ),
                style: .info
            )
            return
        }

        let pid = ProcessInfo.processInfo.processIdentifier
        logRing.info("Relaunching VelaShot application", category: "app")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "i=0; while [ \"$i\" -lt 100 ] && /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; i=$((i+1)); done; /usr/bin/open -n \"$2\"",
            "--",
            String(pid),
            bundleURL.path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            let redacted = MemoryLogRing.redact(error.localizedDescription)
            logRing.error("Failed to spawn relaunch helper: \(redacted)", category: "app")
            showToast(
                L10n.pick(
                    zh: "无法自动重启应用，请手动退出并重新打开 VelaShot",
                    en: "Could not relaunch automatically. Please quit and reopen VelaShot manually.",
                    languageOverride: config.languageOverride
                ),
                style: .error
            )
            return
        }

        NSApp.terminate(nil)
    }

    // MARK: - Configuration & Preferences

    public func updateConfig(_ mutate: (inout ShotConfig) -> Void) {
        let previous = config
        var next = config
        mutate(&next)

        config = next
        configBox.value = next

        if previous.languageOverride != next.languageOverride {
            L10n.setLanguageOverride(next.languageOverride)
        }

        pinManager.applyConfig(next)

        let hotkeysChanged = previous.areaCaptureHotkey != next.areaCaptureHotkey
            || previous.pinHotkey != next.pinHotkey
            || previous.scrollCaptureHotkey != next.scrollCaptureHotkey
            || previous.ocrHotkey != next.ocrHotkey
            || previous.toggleMouseThroughHotkey != next.toggleMouseThroughHotkey
        if hotkeysChanged {
            registerHotkeys()
        }

        if previous.autoCheckForUpdates != next.autoCheckForUpdates {
            updateManager.rescheduleAutoCheck()
        }

        persistConfig(next)
    }

    public func applyHotkeyPreset(_ preset: HotkeyPreset) {
        updateConfig { $0.applyHotkeyPreset(preset) }
        logRing.info("Applied hotkey preset: \(preset.rawValue)", category: "hotkeys")
    }

    /// Opens the Settings window and launches (or jumps within) the interactive Spotlight Walkthrough Tour.
    public func requestOperationGuide(stepID: String? = nil) {
        if let onRequestShowOperationGuide {
            onRequestShowOperationGuide(stepID)
        } else {
            pendingGuideRequest = OperationGuideLaunchRequest(stepID: stepID)
            onRequestShowSettings?(.general)
        }
    }

    /// Re-registers all configured global hotkeys and refreshes conflict status.
    /// Used by Settings after suspending global hotkeys during live shortcut recording.
    public func reregisterHotkeys() {
        registerHotkeys()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        let outcome = launchAtLoginManager.setEnabled(enabled)
        switch outcome {
        case .enabled:
            updateConfig { $0.launchAtLogin = true }

        case .disabled:
            updateConfig { $0.launchAtLogin = false }

        case .requiresApproval:
            updateConfig { $0.launchAtLogin = false }
            logRing.info("Launch at login requires approval in System Settings", category: "app")
            showToast(
                L10n.tr("settings.general.launch_requires_approval", languageOverride: config.languageOverride),
                style: .warning,
                actionTitle: L10n.tr("permission.action.open_settings", languageOverride: config.languageOverride),
                onAction: { [weak self] in
                    self?.launchAtLoginManager.openLoginItemsSettings()
                }
            )

        case .unavailableInDevBinary:
            updateConfig { $0.launchAtLogin = false }
            showToast(
                L10n.tr("settings.general.launch_dev_binary", languageOverride: config.languageOverride),
                style: .info
            )

        case .failed(let detail):
            let redacted = MemoryLogRing.redact(detail)
            logRing.warning("Failed to update launch at login: \(redacted)", category: "app")
            showToast(
                L10n.pick(
                    zh: "无法更新开机自启设置，请在系统设置中检查登录项",
                    en: "Could not update Launch at Login. Check System Settings → Login Items.",
                    languageOverride: config.languageOverride
                ),
                style: .error,
                actionTitle: L10n.tr("permission.action.open_settings", languageOverride: config.languageOverride),
                onAction: { [weak self] in
                    self?.launchAtLoginManager.openLoginItemsSettings()
                }
            )
            let synced = launchAtLoginManager.isEnabled
            if config.launchAtLogin != synced {
                updateConfig { $0.launchAtLogin = synced }
            }
        }
    }

    private func persistConfig(_ cfg: ShotConfig) {
        do {
            try configStore.save(cfg)
        } catch {
            let redacted = MemoryLogRing.redact(error.localizedDescription)
            logRing.warning("Failed to save config.json: \(redacted)", category: "config")
        }
    }

    private func registerHotkeys() {
        _ = hotkeyManager.registerAll(from: config)
        conflictedHotkeys = hotkeyManager.conflictedActions
        if !conflictedHotkeys.isEmpty {
            let names = conflictedHotkeys.map { String(describing: $0) }.sorted().joined(separator: ",")
            logRing.warning("Hotkey registration conflicts: \(names)", category: "hotkeys")
        }
    }

    private func openEditor(with request: EditorLaunchRequest) {
        onEditorWindowDidOpen?()
        editorController.open(request: request, config: config)
    }

    // MARK: - Deep-Link URL Routing (`velashot://`)

    public func handleIncomingURL(_ url: URL) {
        guard let route = URLRouteParser.parse(url) else {
            logRing.warning("Ignored unrecognized URL route", category: "url")
            return
        }

        logRing.info("Handling URL route: \(route)", category: "url")
        switch route {
        case .captureArea(let delaySeconds):
            startAreaCapture(delaySeconds: delaySeconds ?? 0)
        case .captureScroll:
            startScrollingCapture()
        case .captureOCR:
            startOCRCapture()
        case .pinClipboard:
            pinClipboard()
        case .openSettings:
            onRequestShowSettings?(.general)
        case .disableMouseThrough:
            disableAllMouseThrough()
        }
    }

    // MARK: - Primary User Actions

    public func startAreaCapture(
        delaySeconds: Int? = nil,
        initialSelection: DisplayGlobalRect? = nil
    ) {
        guard ensureScreenRecordingReady() else { return }
        if isCaptureInFlightDebounced() { return }
        lastCaptureTriggerUptime = ProcessInfo.processInfo.systemUptime

        cancelActiveCaptureSessionIfNeeded()

        let effectiveDelay = max(0, min(15, delaySeconds ?? config.delaySeconds))
        if effectiveDelay > 0 {
            overlayController.presentDelayCountdown(
                seconds: effectiveDelay,
                onFire: { [weak self] in
                    self?.captureAndPresentOverlay(intent: .area, initialSelection: initialSelection)
                },
                onCancel: { [weak self] in
                    self?.logRing.info("Delayed capture cancelled", category: "capture")
                }
            )
        } else {
            captureAndPresentOverlay(intent: .area, initialSelection: initialSelection)
        }
    }

    public func startDelayedCapture(seconds: Int) {
        startAreaCapture(delaySeconds: max(1, min(15, seconds)))
    }

    public func repeatLastCapture() {
        guard let selection = overlayController.lastSelectionRect ?? lastSelectionRect,
              !selection.isEmpty
        else {
            startAreaCapture(delaySeconds: 0)
            return
        }
        startAreaCapture(delaySeconds: 0, initialSelection: selection)
    }

    public func startScrollingCapture() {
        guard ensureScreenRecordingReady() else { return }
        if isCaptureInFlightDebounced() { return }
        lastCaptureTriggerUptime = ProcessInfo.processInfo.systemUptime
        cancelActiveCaptureSessionIfNeeded()
        captureAndPresentOverlay(intent: .scroll, initialSelection: nil)
    }

    public func startOCRCapture() {
        guard ensureScreenRecordingReady() else { return }
        if isCaptureInFlightDebounced() { return }
        lastCaptureTriggerUptime = ProcessInfo.processInfo.systemUptime
        cancelActiveCaptureSessionIfNeeded()
        // Prewarm Apple Vision ANE model lazily on first OCR trigger (zero idle memory before first OCR).
        VisionOCRService.prewarmIfNeeded(logger: logRing)
        captureAndPresentOverlay(intent: .ocr, initialSelection: nil)
    }

    private func isCaptureInFlightDebounced() -> Bool {
        guard captureTask != nil else { return false }
        return (ProcessInfo.processInfo.systemUptime - lastCaptureTriggerUptime) < 0.35
    }

    public func pinClipboard() {
        _ = pinManager.pinFromClipboard()
    }

    public func disableAllMouseThrough() {
        let count = pinManager.disableAllMouseThrough()
        if count > 0 {
            showToast(
                L10n.tr("menu.disable_all_mouse_through", languageOverride: config.languageOverride),
                style: .info
            )
        }
    }

    public func toggleMouseThroughGlobal() {
        pinManager.toggleMouseThroughGlobal()
    }

    // MARK: - Offline Vision OCR

    public func runOCR(on image: CGImage) async {
        do {
            let result = try await VisionOCRService.recognize(cgImage: image, logger: logRing)
            guard !result.isEmpty else {
                showToast(
                    L10n.tr("ocr.no_text_found", languageOverride: config.languageOverride),
                    style: .info
                )
                return
            }

            let clipboardText = result.combinedClipboardText
            _ = ExportService.copyTextToClipboard(clipboardText)

            let message: String
            if result.lineCount == 0 && !result.qrPayloads.isEmpty {
                message = "\(L10n.tr("ocr.qr_detected", languageOverride: config.languageOverride)) · \(L10n.tr("common.copied", languageOverride: config.languageOverride))"
            } else {
                message = L10n.format("ocr.copied_text", languageOverride: config.languageOverride, clipboardText.count)
            }

            if let qrURL = result.firstQRURL {
                showToast(
                    message,
                    style: .success,
                    actionTitle: L10n.tr("ocr.open_qr_link", languageOverride: config.languageOverride),
                    onAction: {
                        NSWorkspace.shared.open(qrURL)
                    }
                )
            } else {
                showToast(message, style: .success)
            }
        } catch {
            let redacted = MemoryLogRing.redact(error.localizedDescription)
            logRing.error("Offline OCR failed: \(redacted)", category: "ocr")
            showToast(
                L10n.format("ocr.failed", languageOverride: config.languageOverride, error.localizedDescription),
                style: .error
            )
        }
    }

    // MARK: - HUD Toast Notification

    public func showToast(
        _ message: String,
        style: ToastStyle = .info,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        toastHUD.show(
            message: trimmed,
            style: style,
            appearanceMode: config.appearanceMode,
            actionTitle: actionTitle,
            onAction: onAction
        )
    }

    // MARK: - Subsystem Callback Wiring

    private func wireSubsystems() {
        hotkeyManager.onHotkeyTriggered = { [weak self] action in
            guard let self else { return }
            switch action {
            case .areaCapture:
                self.startAreaCapture()
            case .pin:
                self.pinClipboard()
            case .scrollCapture:
                self.startScrollingCapture()
            case .ocr:
                self.startOCRCapture()
            case .toggleMouseThrough:
                self.toggleMouseThroughGlobal()
            }
        }

        // PinManager callbacks
        pinManager.onRefreshCapture = { [weak self] rect, excludedIDs in
            guard let self else { return nil }
            guard let captured = try await self.captureService.captureGlobalRect(
                rect,
                excludingWindowIDs: excludedIDs,
                includeCursor: false
            ) else {
                return nil
            }
            return (captured.image, captured.displayID, captured.scale)
        }

        pinManager.onOpenInEditor = { [weak self] baseImage, metadata, openBackdrop, onCommit in
            guard let self else { return }
            var backdrop = self.config.backdropDefault
            backdrop.enabled = openBackdrop
            let request = EditorLaunchRequest(
                image: baseImage,
                sourceDisplayID: metadata.sourceDisplayID,
                sourceGlobalRect: metadata.sourceGlobalRect.map(DisplayGlobalRect.init),
                captureScale: metadata.captureScale,
                initialAnnotations: metadata.annotations,
                initialBackdrop: backdrop,
                isScrollingResult: false,
                sourceAppName: "Pin",
                onCommitEdits: { updatedImage, outputScale, updatedAnnotations, clearsSourceRect in
                    Task { @MainActor in
                        onCommit(updatedImage, outputScale, updatedAnnotations, clearsSourceRect)
                    }
                }
            )
            self.openEditor(with: request)
        }

        pinManager.onRunOCR = { [weak self] image in
            await self?.runOCR(on: image)
        }

        pinManager.onRenderAnnotatedImage = { baseImage, logicalSize, captureScale, elements in
            AnnotationCanvasRenderer.render(
                baseImage: baseImage,
                logicalSize: logicalSize,
                captureScale: captureScale,
                elements: elements,
                backdrop: nil,
                downscaleTo1x: false
            )
        }

        pinManager.onCopyImage = { [weak self] image in
            guard let self else { return }
            if !ExportService.copyToClipboard(image: image) {
                self.logRing.warning("Failed to copy pinned image to clipboard", category: "export")
                self.showToast(
                    L10n.tr("editor.export.copy_failed", languageOverride: self.config.languageOverride),
                    style: .error
                )
            }
        }

        pinManager.onCopyText = { [weak self] text in
            guard let self else { return }
            _ = ExportService.copyTextToClipboard(text)
            self.showToast(
                L10n.tr("common.copied", languageOverride: self.config.languageOverride),
                style: .success
            )
        }

        pinManager.onSaveImage = { [weak self] image, suggestedName in
            guard let self else { return }
            if let savedURL = ExportService.saveWithPanel(
                image: image,
                suggestedFileName: suggestedName,
                format: self.config.exportFormat,
                jpegQuality: self.config.jpegQuality,
                parentWindow: nil
            ) {
                self.showToast(
                    L10n.format(
                        "editor.export.saved",
                        languageOverride: self.config.languageOverride,
                        savedURL.lastPathComponent
                    ),
                    style: .success
                )
            }
        }

        pinManager.onShowToast = { [weak self] message in
            self?.showToast(message, style: .info)
        }

        // EditorWindowController callbacks
        editorController.onPin = { [weak self] image, sourceGlobalRect, sourceDisplayID, captureScale, annotations in
            guard let self else { return }
            self.pinManager.pinImage(
                image,
                sourceDisplayID: sourceDisplayID,
                sourceGlobalRect: sourceGlobalRect,
                captureScale: captureScale,
                annotations: annotations,
                initialFrameOrigin: nil
            )
        }

        editorController.onRunOCR = { [weak self] image in
            await self?.runOCR(on: image)
        }

        editorController.onShowToast = { [weak self] message in
            self?.showToast(message, style: .info)
        }

        // CaptureOverlayController callbacks
        overlayController.onCaptureIndependentWindow = { [weak self] windowID, includeShadow, snapshot in
            guard let self else { return nil }
            return try await self.captureService.captureIndependentWindow(
                windowID: windowID,
                includeShadow: includeShadow,
                snapshot: snapshot
            )
        }

        overlayController.onCaptureMultiWindows = { [weak self] windowIDs, unionGlobalRect, snapshot in
            guard let self else { return nil }
            return try await self.captureService.captureMultiWindows(
                windowIDs: windowIDs,
                unionGlobalRect: unionGlobalRect,
                includeWallpaper: false,
                snapshot: snapshot
            )
        }

        overlayController.onDetectAXElementRect = { [weak self] globalPoint, targetPID in
            self?.captureService.detectAccessibilityElementRect(
                at: globalPoint,
                targetPID: targetPID,
                timeoutSeconds: 0.09
            )
        }

        overlayController.onDetectAXHierarchy = { [weak self] globalPoint, targetPID, windowRect in
            self?.captureService.detectAccessibilityHierarchy(
                at: globalPoint,
                targetPID: targetPID,
                windowRect: windowRect,
                timeoutSeconds: 0.085
            ) ?? []
        }

        overlayController.onPrescanAXWindow = { [weak self] pid, windowRect in
            self?.captureService.prescanAccessibilityWindowElements(
                pid: pid,
                windowRect: windowRect,
                maxDepth: 4,
                maxElements: 200,
                timeBudgetSeconds: 0.042
            ) ?? []
        }

        overlayController.onColorCopied = { [weak self] formattedColor in
            guard let self else { return }
            _ = ExportService.copyTextToClipboard(formattedColor)
            self.showToast(
                L10n.format("overlay.color.copied", languageOverride: self.config.languageOverride, formattedColor),
                style: .success
            )
        }
    }

    // MARK: - Capture Pipeline Execution

    private enum CaptureIntent {
        case area
        case scroll
        case ocr
    }

    private func ensureScreenRecordingReady() -> Bool {
        permissionManager.refreshStatus()
        if permissionManager.hasScreenRecording {
            return true
        }
        permissionManager.requestScreenRecordingPrompt()
        permissionManager.refreshStatus()
        if permissionManager.hasScreenRecording {
            return true
        }
        showToast(
            L10n.tr("permission.screen_recording.prompt_needed", languageOverride: config.languageOverride),
            style: .warning
        )
        onRequestShowSettings?(.permissions)
        return false
    }

    private func cancelActiveCaptureSessionIfNeeded() {
        captureTask?.cancel()
        captureTask = nil
        if overlayController.isActive {
            overlayController.dismiss()
        }
        if scrollingController.isActive {
            scrollingController.cancel()
        }
    }

    private func captureAndPresentOverlay(
        intent: CaptureIntent,
        initialSelection: DisplayGlobalRect?
    ) {
        let excludedIDs = pinManager.activePinWindowIDs()
        let includeCursor = config.includeCursorInCapture
        let currentConfig = config

        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.captureTask = nil
                }
            }
            do {
                let snapshot = try await self.captureService.captureAllDisplays(
                    excludingWindowIDs: excludedIDs,
                    includeCursor: includeCursor
                )
                guard !Task.isCancelled else { return }

                let onComplete: @MainActor (OverlayCaptureResult) -> Void = { [weak self] result in
                    self?.handleOverlayCompletion(result)
                }
                let onCancel: @MainActor () -> Void = { [weak self] in
                    self?.logRing.info("Capture overlay cancelled", category: "capture")
                }

                let overlayMode: OverlayMode
                switch intent {
                case .area:
                    overlayMode = .standardCapture
                case .scroll:
                    overlayMode = .scrollRegionSelection
                case .ocr:
                    overlayMode = .ocrRegionSelection
                }

                self.overlayController.present(
                    snapshot: snapshot,
                    mode: overlayMode,
                    config: currentConfig,
                    initialSelection: initialSelection,
                    onComplete: onComplete,
                    onCancel: onCancel
                )
            } catch {
                guard !Task.isCancelled else { return }
                let redacted = MemoryLogRing.redact(error.localizedDescription)
                self.logRing.error("Screen capture failed: \(redacted)", category: "capture")
                self.permissionManager.refreshStatus()
                if !self.permissionManager.hasScreenRecording {
                    self.showToast(
                        L10n.tr("permission.screen_recording.prompt_needed", languageOverride: self.config.languageOverride),
                        style: .warning
                    )
                    self.onRequestShowSettings?(.permissions)
                } else {
                    self.showToast(
                        L10n.format("capture.failed", languageOverride: self.config.languageOverride, error.localizedDescription),
                        style: .error
                    )
                }
            }
        }
    }

    private func handleOverlayCompletion(_ result: OverlayCaptureResult) {
        if !result.sourceGlobalRect.isEmpty {
            lastSelectionRect = result.sourceGlobalRect
            hasLastSelection = true
        } else if let overlayLast = overlayController.lastSelectionRect, !overlayLast.isEmpty {
            lastSelectionRect = overlayLast
            hasLastSelection = true
        }

        let logicalSize = CGSize(
            width: max(1.0, Double(result.image.width) / max(1.0, result.captureScale)),
            height: max(1.0, Double(result.image.height) / max(1.0, result.captureScale))
        )

        switch result.action {
        case .copy:
            // CaptureOverlayController already renders annotations & optional 1x downscale for .copy.
            let finalImage = result.image
            if ExportService.copyToClipboard(image: finalImage, scale: result.captureScale) {
                showToast(
                    L10n.tr("editor.export.copied", languageOverride: config.languageOverride),
                    style: .success
                )
            } else {
                logRing.error(
                    "Clipboard image write failed (size=\(finalImage.width)x\(finalImage.height))",
                    category: "export"
                )
                showToast(
                    L10n.tr("editor.export.copy_failed", languageOverride: config.languageOverride),
                    style: .error
                )
            }
            ExportService.autoArchiveInBackgroundIfEnabled(
                image: finalImage,
                config: config,
                appName: result.sourceAppName
            )

        case .save:
            // CaptureOverlayController already renders annotations & optional 1x downscale for .save.
            let finalImage = result.image
            let suggestedName = FileNameTemplate.resolve(
                template: config.fileNameTemplate,
                width: finalImage.width,
                height: finalImage.height,
                appName: result.sourceAppName,
                format: config.exportFormat
            )
            if let savedURL = ExportService.saveWithPanel(
                image: finalImage,
                suggestedFileName: suggestedName,
                format: config.exportFormat,
                jpegQuality: config.jpegQuality,
                parentWindow: nil
            ) {
                showToast(
                    L10n.format(
                        "editor.export.saved",
                        languageOverride: config.languageOverride,
                        savedURL.lastPathComponent
                    ),
                    style: .success
                )
            }

        case .pin:
            let pinBase: CGImage
            if result.downscaleTo1x {
                pinBase = AnnotationCanvasRenderer.render(
                    baseImage: result.image,
                    logicalSize: logicalSize,
                    captureScale: result.captureScale,
                    elements: [],
                    backdrop: nil,
                    downscaleTo1x: true
                ) ?? result.image
            } else {
                pinBase = result.image
            }
            let pinScale = result.downscaleTo1x ? 1.0 : result.captureScale
            pinManager.pinImage(
                pinBase,
                sourceDisplayID: result.sourceDisplayID,
                sourceGlobalRect: result.sourceGlobalRect,
                captureScale: pinScale,
                annotations: result.annotations,
                initialFrameOrigin: nil
            )

        case .runOCR:
            let ocrImage = result.image
            Task { @MainActor [weak self] in
                await self?.runOCR(on: ocrImage)
            }

        case .startScroll:
            beginScrollingCapture(
                region: result.sourceGlobalRect,
                displayID: result.sourceDisplayID,
                scaleFactor: result.captureScale,
                sourceAppName: result.sourceAppName
            )

        case .openEditor, .openBackdropEditor:
            var backdrop = config.backdropDefault
            if result.action == .openBackdropEditor {
                backdrop.enabled = true
            }
            let request = EditorLaunchRequest(
                image: result.image,
                sourceDisplayID: result.sourceDisplayID,
                sourceGlobalRect: result.sourceGlobalRect,
                captureScale: result.captureScale,
                initialAnnotations: result.annotations,
                initialBackdrop: backdrop,
                isScrollingResult: false,
                sourceAppName: result.sourceAppName,
                onCommitEdits: nil
            )
            openEditor(with: request)
        }
    }

    private func beginScrollingCapture(
        region: DisplayGlobalRect,
        displayID: UInt32,
        scaleFactor: Double,
        sourceAppName: String?
    ) {
        let excludedIDs = pinManager.activePinWindowIDs()
        scrollingController.start(
            region: region,
            displayID: displayID,
            scaleFactor: scaleFactor,
            config: config.scrollConfig,
            excludingWindowIDs: excludedIDs,
            onFinished: { [weak self] stitchedImage, _, finalScale in
                guard let self else { return }
                // Pass `sourceGlobalRect: nil` so pinned scrolling captures can never be overwritten
                // by a single-frame screen region recapture via ⌘R Refresh Pin.
                let request = EditorLaunchRequest(
                    image: stitchedImage,
                    sourceDisplayID: displayID,
                    sourceGlobalRect: nil,
                    captureScale: finalScale,
                    initialAnnotations: [],
                    initialBackdrop: self.config.backdropDefault,
                    isScrollingResult: true,
                    sourceAppName: sourceAppName,
                    onCommitEdits: nil
                )
                self.openEditor(with: request)
            },
            onCancelled: { [weak self] in
                self?.logRing.info("Scrolling capture cancelled", category: "scroll")
            },
            languageOverride: config.languageOverride,
            onRequestAccessibilitySettings: { [weak self] in
                self?.permissionManager.openAccessibilitySettings()
            }
        )
    }
}

// MARK: - Internal Config Box

private final class ConfigBox {
    var value: ShotConfig
    init(_ value: ShotConfig) {
        self.value = value
    }
}

// MARK: - Lightweight Non-Activating HUD Toast Pill

@MainActor
private final class ToastHUDController {
    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    func show(
        message: String,
        style: ToastStyle,
        appearanceMode: AppAppearanceMode,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil
    ) {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil

        let systemDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let theme = VelaShotTheme.resolved(for: appearanceMode, systemIsDark: systemDark)

        let isInteractive = (actionTitle != nil && onAction != nil)
        let wrappedAction: (() -> Void)? = isInteractive
            ? { [weak self] in
                self?.dismiss()
                onAction?()
            }
            : nil

        let toastView = ToastPillView(
            message: message,
            style: style,
            theme: theme,
            actionTitle: actionTitle,
            onAction: wrappedAction
        )
        let hostingView = NSHostingView(rootView: toastView)
        hostingView.layoutSubtreeIfNeeded()
        let fittingSize = hostingView.fittingSize
        let maxWidth: CGFloat = isInteractive ? 540 : 450
        let width = min(maxWidth, max(168, ceil(fittingSize.width)))
        let height = max(40, ceil(fittingSize.height))

        let panel = ensurePanel(size: NSSize(width: width, height: height))
        panel.ignoresMouseEvents = !isInteractive
        panel.contentView = hostingView
        panel.setContentSize(NSSize(width: width, height: height))
        panel.invalidateShadow()

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        if let visible = screen?.visibleFrame {
            let originX = visible.midX - width * 0.5
            let originY = visible.minY + 68
            panel.setFrameOrigin(NSPoint(x: originX.rounded(), y: originY.rounded()))
        }

        panel.alphaValue = 0
        panel.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 1.0
        }

        let displayDuration: TimeInterval = isInteractive ? 5.0 : 2.2
        let workItem = DispatchWorkItem { [weak self] in
            self?.fadeOutAndHide()
        }
        dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + displayDuration, execute: workItem)
    }

    func dismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        if let existing = panel {
            existing.orderOut(nil)
            existing.close()
            panel = nil
        }
    }

    private func fadeOutAndHide() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                if self?.panel?.alphaValue == 0 {
                    self?.panel?.orderOut(nil)
                }
            }
        })
    }

    private func ensurePanel(size: NSSize) -> NSPanel {
        if let existing = panel {
            return existing
        }
        let created = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.appearance = NSAppearance(named: .darkAqua)
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.ignoresMouseEvents = true
        created.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) + 1)
        created.hidesOnDeactivate = false
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel = created
        return created
    }
}

private struct ToastPillView: View {
    let message: String
    let style: ToastStyle
    let theme: VelaShotTheme
    let actionTitle: String?
    let onAction: (() -> Void)?

    @State private var isActionHovered = false

    private var iconName: String {
        switch style {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.circle.fill"
        }
    }

    private var tintColor: Color {
        switch style {
        case .success: return VelaShotTheme.dark.success
        case .info: return VelaShotTheme.dark.tealBrand
        case .warning: return VelaShotTheme.dark.warning
        case .error: return VelaShotTheme.dark.danger
        }
    }

    var body: some View {
        let capsule = Capsule(style: .continuous)
        let hasAction = (actionTitle?.isEmpty == false && onAction != nil)
        HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(tintColor.opacity(0.20))
                    .frame(width: 24, height: 24)
                Image(systemName: iconName)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(tintColor)
            }

            Text(message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.96))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let actionTitle, !actionTitle.isEmpty, let onAction {
                Button(action: onAction) {
                    Text(actionTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(
                            capsule.fill(theme.accentGradient)
                        )
                        .overlay(
                            capsule.fill(Color.white.opacity(isActionHovered ? 0.14 : 0.0))
                        )
                        .overlay(
                            capsule.strokeBorder(theme.specularGlossBorder, lineWidth: 0.85)
                        )
                        .shadow(
                            color: Color(.sRGB, red: 0.0, green: 113.0 / 255.0, blue: 227.0 / 255.0, opacity: isActionHovered ? 0.50 : 0.30),
                            radius: isActionHovered ? 6 : 4,
                            x: 0,
                            y: 1.5
                        )
                }
                .buttonStyle(.plain)
                .onHover { isActionHovered = $0 }
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, hasAction ? 10 : 15)
        .padding(.vertical, 8.5)
        .background(
            theme.deepNavy.opacity(0.68),
            in: capsule
        )
        .background(.ultraThinMaterial, in: capsule)
        .overlay(
            capsule
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.28),
                            Color.white.opacity(0.12),
                            Color.white.opacity(0.06)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1.0
                )
        )
        .overlay(
            capsule
                .strokeBorder(tintColor.opacity(0.22), lineWidth: 0.6)
        )
        .environment(\.colorScheme, .dark)
    }
}
