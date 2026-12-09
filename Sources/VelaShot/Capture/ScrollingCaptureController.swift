import AppKit
import ApplicationServices
import Carbon
import Combine
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
import ScreenCaptureKit
import SwiftUI
import VelaShotCore

/// Live status state rendered in the floating scrolling capture HUD.
public enum ScrollCaptureHUDState: Equatable, Sendable {
    case manualReady
    case autoScrolling
    case paused
    case lowConfidence
    case bottomReached
    case limitReached
    case compositing
}

/// Interactive scrolling screenshot controller combining ScreenCaptureKit live streaming,
/// append-only `ScrollStitchSession` stitching, optional Accessibility auto-scrolling,
/// and non-captured floating HUD overlays.
@MainActor
public final class ScrollingCaptureController {
    public private(set) var isActive: Bool = false

    private let logger: MemoryLogRing?
    private let captureService: ScreenCaptureService
    private let ownPID: pid_t
    private let stitchQueue = DispatchQueue(
        label: "app.velacloud.velashot.scroll.stitch",
        qos: .userInitiated
    )

    // Session parameters & callbacks
    private var sessionGeneration: UInt64 = 0
    private var activeRegion: DisplayGlobalRect = .zero
    private var activeDisplayID: UInt32 = 0
    private var activeScaleFactor: Double = 2.0
    private var activeConfig: ScrollCaptureConfig = ScrollCaptureConfig()
    private var activeExcludedWindowIDs: Set<CGWindowID> = []
    private var activeLanguageOverride: String?
    private var onFinishedCallback: (@MainActor (CGImage, DisplayGlobalRect, Double) -> Void)?
    private var onCancelledCallback: (@MainActor () -> Void)?
    private var onRequestAccessibilitySettingsCallback: (@MainActor () -> Void)?

    // Stream & stitch worker state
    private var stream: SCStream?
    private var streamBridge: ScrollStreamOutputBridge?
    private var stitchWorker: ScrollStitchWorker?
    private var streamStartTask: Task<Void, Never>?
    private var autoFinishTask: Task<Void, Never>?
    private var isFinishing: Bool = false

    // Auto-scroll state
    private var isAutoScrolling: Bool = false
    nonisolated(unsafe) private var autoScrollTimer: Timer?
    private var autoScrollAnchorMouseLocation: NSPoint = .zero
    private var autoScrollWarpGraceUntil: TimeInterval = 0
    private var latestVisualProgressEpoch: UInt64 = 0
    private var lastAutoScrollEpoch: UInt64 = 0
    private var awaitingAutoScrollDelta: Bool = false
    private var autoScrollStallSteps: Int = 0
    private var lastSyntheticScrollTimestamp: TimeInterval = 0

    // HUD panels & view model
    private let hudModel = ScrollHUDViewModel()
    private var borderPanel: NSPanel?
    private var borderView: ScrollRegionBorderView?
    private var controlBarPanel: NSPanel?
    private var controlBarHostingView: FirstMouseHostingView<ScrollControlBarView>?
    private var previewPanel: NSPanel?
    private var activeDisplayAppKitRect: CGRect = .zero
    private var activeRegionAppKitRect: CGRect = .zero

    // Temporary Carbon hotkeys ('VSCR') & fallback monitors (nonisolated(unsafe) for clean deinit teardown)
    nonisolated private static let scrollHotKeySignature: OSType = 0x5653_4352 // 'VSCR'
    nonisolated(unsafe) private var scrollHotKeyHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var scrollHotKeyRefs: [EventHotKeyRef] = []
    private var registeredCarbonKeyCodes: Set<UInt16> = []
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var localMouseMonitor: Any?
    nonisolated(unsafe) private var globalMouseMonitor: Any?

    public init(logger: MemoryLogRing? = nil) {
        self.logger = logger
        self.captureService = ScreenCaptureService(logger: logger)
        self.ownPID = ProcessInfo.processInfo.processIdentifier
    }

    deinit {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        for ref in scrollHotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        scrollHotKeyRefs.removeAll()
        if let handler = scrollHotKeyHandlerRef {
            RemoveEventHandler(handler)
            scrollHotKeyHandlerRef = nil
        }
        if let monitor = localKeyMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = localMouseMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = globalMouseMonitor { NSEvent.removeMonitor(monitor) }
    }

    /// Starts a new live scrolling capture session over `region`.
    public func start(
        region: DisplayGlobalRect,
        displayID: UInt32,
        scaleFactor: Double,
        config: ScrollCaptureConfig,
        excludingWindowIDs: Set<CGWindowID>,
        onFinished: @escaping @MainActor (CGImage, DisplayGlobalRect, Double) -> Void,
        onCancelled: @escaping @MainActor () -> Void,
        languageOverride: String? = nil,
        onRequestAccessibilitySettings: (@MainActor () -> Void)? = nil
    ) {
        if isActive {
            teardown(resetWorker: true)
        }

        let stdRegion = region.standardized
        guard !stdRegion.isEmpty else {
            onCancelled()
            return
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration

        isActive = true
        isFinishing = false
        isAutoScrolling = false
        activeRegion = stdRegion
        activeDisplayID = displayID
        activeScaleFactor = scaleFactor > 0 ? scaleFactor : 2.0
        activeConfig = config
        activeExcludedWindowIDs = excludingWindowIDs
        activeLanguageOverride = languageOverride
        onFinishedCallback = onFinished
        onCancelledCallback = onCancelled
        onRequestAccessibilitySettingsCallback = onRequestAccessibilitySettings

        latestVisualProgressEpoch = 0
        lastAutoScrollEpoch = 0
        awaitingAutoScrollDelta = false
        autoScrollStallSteps = 0
        autoScrollWarpGraceUntil = 0
        lastSyntheticScrollTimestamp = 0

        let worker = ScrollStitchWorker(config: config)
        stitchWorker = worker

        installKeyboardControls()

        hudModel.reset(
            initialHeightPixels: Int((stdRegion.height * activeScaleFactor).rounded()),
            languageOverride: languageOverride,
            initialHintText: defaultManualHintText()
        )

        let layout = captureService.currentDisplayLayout()
        presentHUDPanels(for: stdRegion, displayID: displayID, layout: layout)

        logger?.info(
            "Starting scrolling capture: display=\(displayID), logicalSize=\(Int(stdRegion.width))x\(Int(stdRegion.height)), scale=\(activeScaleFactor)",
            category: "scroll"
        )

        let hudWindowIDs = collectHUDWindowIDs()
        let combinedExcluded = excludingWindowIDs.union(hudWindowIDs)

        streamStartTask = Task { [weak self] in
            guard let self else { return }
            await self.startCaptureStream(
                generation: generation,
                region: stdRegion,
                displayID: displayID,
                scaleFactor: self.activeScaleFactor,
                layout: layout,
                hudWindowIDs: hudWindowIDs,
                excludedWindowIDs: combinedExcluded,
                worker: worker
            )
        }
    }

    /// Toggles between manual-scroll ready state and Accessibility-driven auto-scroll.
    /// When Accessibility permission is not granted, shows a non-blocking HUD hint while keeping manual scroll active.
    public func toggleAutoScroll() {
        guard isActive, !isFinishing else { return }

        if isAutoScrolling {
            pauseAutoScroll(userInitiated: true)
            return
        }

        guard AXIsProcessTrusted() else {
            hudModel.showNoAccessibilityHint = true
            hudModel.hintText = L10n.tr(
                "scroll.hint.no_ax_manual_only",
                languageOverride: activeLanguageOverride
            )
            updateControlBarFrameIfNeeded()
            logger?.info("Auto-scroll requested without Accessibility permission; remaining in manual mode", category: "scroll")
            return
        }

        startAutoScroll()
    }

    /// Stops live capture, composes the full-resolution stitched image, tears down HUD panels,
    /// releases all strip buffers, and invokes `onFinished`.
    public func stopAndFinish() {
        guard isActive, !isFinishing else { return }
        isFinishing = true

        let generation = sessionGeneration
        let finishRegion = activeRegion
        let finishScale = activeScaleFactor
        let finishCallback = onFinishedCallback
        let cancelCallback = onCancelledCallback
        let excludedIDs = activeExcludedWindowIDs.union(collectHUDWindowIDs())
        let activeWorker = stitchWorker
        let activeStream = stream
        let activeBridge = streamBridge
        let stitchQueue = self.stitchQueue

        // Clear stream references and detach output synchronously before async stop so `teardown()`
        // cannot call `stopCapture()` a second time and no more sample buffers are delivered.
        stream = nil
        streamBridge = nil
        if let activeStream, let activeBridge {
            try? activeStream.removeStreamOutput(activeBridge, type: .screen)
        }

        stopAutoScrollTimer()
        autoFinishTask?.cancel()
        autoFinishTask = nil
        streamStartTask?.cancel()
        streamStartTask = nil
        removeKeyboardControls()

        hudModel.status = .compositing
        borderView?.updateState(.compositing)

        Task { [weak self] in
            if let activeStream {
                try? await activeStream.stopCapture()
            }

            let stitchedImage: CGImage? = await withCheckedContinuation { continuation in
                stitchQueue.async {
                    let result = activeWorker?.composeAndRelease()
                    continuation.resume(returning: result)
                }
            }

            var resolvedImage = stitchedImage
            var resolvedScale = finishScale

            if resolvedImage == nil, let self, self.sessionGeneration == generation {
                // Fallback if user finished before SCStream emitted its very first frame.
                if let fallback = try? await self.captureService.captureGlobalRect(
                    finishRegion,
                    excludingWindowIDs: excludedIDs,
                    includeCursor: false
                ) {
                    resolvedImage = fallback.image
                    resolvedScale = fallback.scale
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.teardown(resetWorker: false)

                if let image = resolvedImage {
                    self.logger?.info(
                        "Scrolling capture finished: finalSize=\(image.width)x\(image.height)",
                        category: "scroll"
                    )
                    finishCallback?(image, finishRegion, resolvedScale)
                } else {
                    self.logger?.warning("Scrolling capture produced no image; invoking cancel callback", category: "scroll")
                    cancelCallback?()
                }
            }
        }
    }

    /// Cancels the scrolling capture session immediately, releasing all HUD windows and strip buffers.
    public func cancel() {
        guard isActive else { return }
        let cancelCallback = onCancelledCallback
        logger?.info("Scrolling capture cancelled by user", category: "scroll")
        teardown(resetWorker: true)
        cancelCallback?()
    }

    // MARK: - Stream Setup & Frame Processing

    private func startCaptureStream(
        generation: UInt64,
        region: DisplayGlobalRect,
        displayID: UInt32,
        scaleFactor: Double,
        layout: DisplayLayoutSnapshot,
        hudWindowIDs: Set<CGWindowID>,
        excludedWindowIDs: Set<CGWindowID>,
        worker: ScrollStitchWorker
    ) async {
        do {
            var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard !Task.isCancelled, isActive, sessionGeneration == generation else { return }

            let targetDescriptor = layout.display(id: displayID)
                ?? layout.primaryOverlapDisplay(for: region)
                ?? layout.primaryDisplay
            let resolvedDisplayID = targetDescriptor?.id ?? displayID

            guard let scDisplay = content.displays.first(where: { $0.displayID == resolvedDisplayID })
                ?? content.displays.first else {
                logger?.error("Scrolling capture failed: display not found", category: "scroll")
                cancel()
                return
            }

            let displayGlobal = targetDescriptor?.globalFrame ?? DisplayGlobalRect(
                x: Double(scDisplay.frame.origin.x),
                y: Double(scDisplay.frame.origin.y),
                width: Double(scDisplay.frame.size.width),
                height: Double(scDisplay.frame.size.height)
            )
            let clipped = region.rawRect.intersection(displayGlobal.rawRect)
            guard !clipped.isEmpty else {
                logger?.error("Scrolling capture failed: clipped region is empty", category: "scroll")
                cancel()
                return
            }

            // Fast path: exclude VelaShot by `SCRunningApplication` so newly ordered HUD panels are
            // excluded immediately at WindowServer level without sleeping 40ms + re-fetching SCShareableContent!
            let ownSCApp = content.applications.first(where: { $0.processID == ownPID })
            let hasExternalExcludedWindows = content.windows.contains { window in
                excludedWindowIDs.contains(window.windowID) && window.owningApplication?.processID != ownPID
            }

            let filter: SCContentFilter
            if let ownSCApp, !hasExternalExcludedWindows {
                filter = SCContentFilter(
                    display: scDisplay,
                    excludingApplications: [ownSCApp],
                    exceptingWindows: []
                )
            } else {
                // Fallback when excluding external non-VelaShot windows: ensure HUD panels appear in content.windows.
                let visibleIDs = Set(content.windows.map(\.windowID))
                if !hudWindowIDs.isSubset(of: visibleIDs) {
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    guard !Task.isCancelled, isActive, sessionGeneration == generation else { return }
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                }
                let excludedSCWindows = content.windows.filter { window in
                    excludedWindowIDs.contains(window.windowID) || window.owningApplication?.processID == ownPID
                }
                filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
            }
            filter.includeMenuBar = true

            let filterScale = Double(filter.pointPixelScale)
            let effectiveScale = filterScale > 0 ? filterScale : scaleFactor
            activeScaleFactor = effectiveScale

            let localSourceRect = CGRect(
                x: clipped.x - displayGlobal.x,
                y: clipped.y - displayGlobal.y,
                width: clipped.width,
                height: clipped.height
            )

            let streamConfig = SCStreamConfiguration()
            streamConfig.sourceRect = localSourceRect
            streamConfig.width = max(2, Int((Double(localSourceRect.width) * effectiveScale).rounded()))
            streamConfig.height = max(2, Int((Double(localSourceRect.height) * effectiveScale).rounded()))
            streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
            streamConfig.showsCursor = false
            streamConfig.captureResolution = .best
            streamConfig.queueDepth = 3
            streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: 60)

            let bridge = ScrollStreamOutputBridge(
                onSampleBuffer: { [weak self, weak worker] sampleBuffer in
                    guard let worker else { return }
                    worker.processSampleBuffer(sampleBuffer) { [weak self] progress, thumbCG, epoch in
                        self?.handleStitchProgress(
                            generation: generation,
                            progress: progress,
                            thumbnailCGImage: thumbCG,
                            visualEpoch: epoch
                        )
                    }
                },
                onStreamStopped: { [weak self] error in
                    let errorDescription = error.localizedDescription
                    Task { @MainActor [weak self] in
                        guard let self, self.isActive, !self.isFinishing, self.sessionGeneration == generation else {
                            return
                        }
                        self.logger?.warning(
                            "SCStream stopped unexpectedly during scroll capture: \(errorDescription)",
                            category: "scroll"
                        )
                        self.stopAndFinish()
                    }
                }
            )

            let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: bridge)
            try scStream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: stitchQueue)

            guard !Task.isCancelled, isActive, !isFinishing, sessionGeneration == generation else {
                try? scStream.removeStreamOutput(bridge, type: .screen)
                return
            }

            try await scStream.startCapture()

            // Assign `self.stream` only after `startCapture()` resolves and session is still live so
            // `teardown()` / `stopAndFinish()` and `startCaptureStream` can never call `stopCapture()` twice concurrently.
            guard !Task.isCancelled, isActive, !isFinishing, sessionGeneration == generation else {
                try? scStream.removeStreamOutput(bridge, type: .screen)
                try? await scStream.stopCapture()
                return
            }

            self.streamBridge = bridge
            self.stream = scStream

            logger?.info(
                "Scrolling SCStream started: capturePixels=\(streamConfig.width)x\(streamConfig.height)",
                category: "scroll"
            )
        } catch {
            guard isActive, !isFinishing, sessionGeneration == generation else { return }
            logger?.error("Failed to start scrolling SCStream: \(error.localizedDescription)", category: "scroll")
            cancel()
        }
    }

    private func handleStitchProgress(
        generation: UInt64,
        progress: ScrollStitchProgress,
        thumbnailCGImage: CGImage?,
        visualEpoch: UInt64
    ) {
        guard isActive, !isFinishing, sessionGeneration == generation else { return }

        let didAdvance = visualEpoch != latestVisualProgressEpoch
        latestVisualProgressEpoch = visualEpoch

        hudModel.frameCount = progress.frameCount
        hudModel.totalHeightPixels = progress.totalHeightPixels
        hudModel.estimatedMemoryMB = Double(progress.estimatedMemoryBytes) / (1024.0 * 1024.0)
        hudModel.hasStickyExclusions = (progress.detectedStickyTop > 0 || progress.detectedStickyBottom > 0)

        if let thumbCG = thumbnailCGImage {
            let thumbSize = NSSize(width: Double(thumbCG.width), height: Double(thumbCG.height))
            hudModel.previewImage = NSImage(cgImage: thumbCG, size: thumbSize)
        }

        if let stopReason = progress.shouldStopReason {
            handleGuardrailOrBottomStop(stopReason, generation: generation)
            return
        }

        if progress.lowConfidenceWarning {
            hudModel.status = .lowConfidence
            hudModel.hintText = L10n.tr(
                "scroll.tip.low_confidence",
                languageOverride: activeLanguageOverride
            )
            borderView?.updateState(.lowConfidence)
        } else if isAutoScrolling {
            hudModel.status = .autoScrolling
            hudModel.hintText = L10n.tr(
                "scroll.hint.move_mouse_to_pause",
                languageOverride: activeLanguageOverride
            )
            borderView?.updateState(.autoScrolling)

            // Visual closed-loop adaptive auto-scroll: once a scroll step visually commits (`lastDeltaY > 0`),
            // reset stall tracking and schedule the next step after a short adaptive settle window while
            // preserving `activeConfig.autoScrollIntervalMs` as the slow-page / stall watchdog floor.
            if didAdvance && progress.lastDeltaY > 0 {
                autoScrollStallSteps = 0
                lastAutoScrollEpoch = visualEpoch
                if awaitingAutoScrollDelta {
                    awaitingAutoScrollDelta = false
                    let elapsed = max(0.0, ProcessInfo.processInfo.systemUptime - lastSyntheticScrollTimestamp)
                    let remaining = max(0.025, adaptiveAutoScrollSettleDelay - elapsed)
                    scheduleNextAutoScrollTick(after: remaining)
                }
            }
        } else if didAdvance || hudModel.status == .lowConfidence {
            hudModel.status = .manualReady
            if !hudModel.showNoAccessibilityHint {
                hudModel.hintText = defaultManualHintText()
            }
            borderView?.updateState(.manualReady)
        }
    }

    private func handleGuardrailOrBottomStop(_ reason: ScrollStitchStopReason, generation: UInt64) {
        stopAutoScrollTimer()
        switch reason {
        case .bottomReached:
            hudModel.status = .bottomReached
            hudModel.hintText = L10n.tr(
                "scroll.status.bottom_reached",
                languageOverride: activeLanguageOverride
            )
            borderView?.updateState(.bottomReached)
            logger?.info("Scrolling capture reached bottom; finishing cleanly", category: "scroll")
            scheduleAutoFinish(generation: generation, delayNanoseconds: 350_000_000)

        case .maxHeightReached, .maxFramesReached, .maxMemoryReached:
            hudModel.status = .limitReached
            hudModel.hintText = L10n.tr(
                "scroll.status.limit_reached",
                languageOverride: activeLanguageOverride
            )
            borderView?.updateState(.limitReached)
            logger?.info("Scrolling capture hit safety limit (\(reason.rawValue)); finishing cleanly", category: "scroll")
            scheduleAutoFinish(generation: generation, delayNanoseconds: 450_000_000)

        case .userFinished:
            stopAndFinish()
        }
    }

    private func scheduleAutoFinish(generation: UInt64, delayNanoseconds: UInt64) {
        autoFinishTask?.cancel()
        autoFinishTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.isActive, !self.isFinishing, self.sessionGeneration == generation else {
                    return
                }
                self.stopAndFinish()
            }
        }
    }

    // MARK: - Auto-Scroll Engine

    private func startAutoScroll() {
        isAutoScrolling = true
        hudModel.showNoAccessibilityHint = false
        hudModel.status = .autoScrolling
        hudModel.isAutoScrolling = true
        hudModel.hintText = L10n.tr(
            "scroll.hint.move_mouse_to_pause",
            languageOverride: activeLanguageOverride
        )
        borderView?.updateState(.autoScrolling)

        // Ensure the hardware cursor rests inside `activeRegion` before sending scroll wheel events
        // (e.g. when the user clicked the external floating "Auto-Scroll" HUD button).
        let layout = captureService.currentDisplayLayout()
        let currentAppKitMouse = NSEvent.mouseLocation
        let currentGlobalMouse = layout.toGlobalPoint(
            Point2D(x: Double(currentAppKitMouse.x), y: Double(currentAppKitMouse.y))
        )
        if !activeRegion.rawRect.contains(currentGlobalMouse) {
            let targetCenter = CGPoint(
                x: activeRegion.rawRect.midX,
                y: activeRegion.rawRect.midY
            )
            _ = CGWarpMouseCursorPosition(targetCenter)
            _ = CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
            autoScrollWarpGraceUntil = ProcessInfo.processInfo.systemUptime + 0.180
        } else {
            autoScrollWarpGraceUntil = 0
        }

        autoScrollAnchorMouseLocation = NSEvent.mouseLocation
        lastAutoScrollEpoch = latestVisualProgressEpoch
        awaitingAutoScrollDelta = false
        autoScrollStallSteps = 0
        lastSyntheticScrollTimestamp = 0

        installAutoScrollMouseMonitors()

        // Trigger the first scroll step immediately for crisp responsiveness;
        // `performAutoScrollTick()` arms the single adaptive/watchdog timer cleanly.
        performAutoScrollTick()
    }

    private var configuredAutoScrollInterval: TimeInterval {
        max(0.06, Double(activeConfig.autoScrollIntervalMs) / 1000.0)
    }

    private var adaptiveAutoScrollSettleDelay: TimeInterval {
        let configured = configuredAutoScrollInterval
        return min(configured, max(0.055, configured * 0.5))
    }

    private func scheduleNextAutoScrollTick(after delay: TimeInterval) {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        guard isActive, isAutoScrolling, !isFinishing else { return }

        let safeDelay = max(0.015, delay)
        let timer = Timer(timeInterval: safeDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performAutoScrollTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoScrollTimer = timer
    }

    private func pauseAutoScroll(userInitiated: Bool) {
        guard isAutoScrolling else { return }
        stopAutoScrollTimer()

        hudModel.status = .paused
        hudModel.hintText = defaultManualHintText()
        borderView?.updateState(.paused)

        if userInitiated {
            logger?.info("Auto-scroll paused by user", category: "scroll")
        }
    }

    private func stopAutoScrollTimer() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        removeAutoScrollMouseMonitors()
        isAutoScrolling = false
        hudModel.isAutoScrolling = false
        awaitingAutoScrollDelta = false
        autoScrollStallSteps = 0
        autoScrollWarpGraceUntil = 0
        lastSyntheticScrollTimestamp = 0
    }

    private func performAutoScrollTick() {
        guard isActive, isAutoScrolling, !isFinishing else {
            stopAutoScrollTimer()
            return
        }

        if awaitingAutoScrollDelta {
            if latestVisualProgressEpoch == lastAutoScrollEpoch {
                autoScrollStallSteps += 1
                if autoScrollStallSteps >= max(2, activeConfig.bottomOutConsecutiveFrames) {
                    handleGuardrailOrBottomStop(.bottomReached, generation: sessionGeneration)
                    return
                }
            } else {
                autoScrollStallSteps = 0
                lastAutoScrollEpoch = latestVisualProgressEpoch
            }
        } else {
            lastAutoScrollEpoch = latestVisualProgressEpoch
        }

        postSyntheticScrollStep(pixels: activeConfig.autoScrollStepPixels)
        awaitingAutoScrollDelta = true
        lastSyntheticScrollTimestamp = ProcessInfo.processInfo.systemUptime
        scheduleNextAutoScrollTick(after: configuredAutoScrollInterval)
    }

    private func postSyntheticScrollStep(pixels: Int) {
        let step = max(1, min(1_200, pixels))
        guard let source = CGEventSource(stateID: .hidSystemState),
              let scrollEvent = CGEvent(
                  scrollWheelEvent2Source: source,
                  units: .pixel,
                  wheelCount: 1,
                  wheel1: -Int32(step),
                  wheel2: 0,
                  wheel3: 0
              ) else {
            return
        }

        scrollEvent.location = CGPoint(
            x: activeRegion.rawRect.midX,
            y: activeRegion.rawRect.midY
        )
        scrollEvent.post(tap: .cghidEventTap)
    }

    // MARK: - Carbon Hotkeys & Auto-Scroll Mouse Takeover

    private enum ScrollHotKeyID: UInt32, CaseIterable, Sendable {
        case toggleAutoScrollSpace = 1 // keyCode 49 (Space)
        case finishReturn = 2          // keyCode 36 (Return)
        case finishNumpadEnter = 3     // keyCode 76 (Numpad Enter)
        case cancelEscape = 4          // keyCode 53 (Escape)

        var keyCode: UInt32 {
            switch self {
            case .toggleAutoScrollSpace: return 49
            case .finishReturn: return 36
            case .finishNumpadEnter: return 76
            case .cancelEscape: return 53
            }
        }
    }

    private enum AutoScrollMouseEventKind: Sendable {
        case click
        case move
    }

    private func installKeyboardControls() {
        removeKeyboardControls()
        registerScrollHotKeys()

        // Local monitor fallback only for any keyCode that could not be bound via Carbon hotkeys.
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags
            return self.handleLocalKeyDown(keyCode: keyCode, modifierFlags: modifiers) ? nil : event
        }
    }

    private func removeKeyboardControls() {
        unregisterScrollHotKeys()
        registeredCarbonKeyCodes.removeAll()
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    private func registerScrollHotKeys() {
        unregisterScrollHotKeys()
        registeredCarbonKeyCodes.removeAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                let controller = Unmanaged<ScrollingCaptureController>.fromOpaque(userData).takeUnretainedValue()
                return controller.handleScrollHotKeyEvent(eventRef)
            },
            1,
            &eventType,
            userData,
            &handlerRef
        )

        guard installStatus == noErr, let handlerRef else {
            logger?.warning("Failed to install scrolling Carbon hotkey handler: status=\(installStatus)", category: "scroll")
            return
        }
        scrollHotKeyHandlerRef = handlerRef

        for item in ScrollHotKeyID.allCases {
            let hotKeyID = EventHotKeyID(signature: Self.scrollHotKeySignature, id: item.rawValue)
            var newRef: EventHotKeyRef?
            let status = RegisterEventHotKey(
                item.keyCode,
                0,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &newRef
            )
            if status == noErr, let newRef {
                scrollHotKeyRefs.append(newRef)
                registeredCarbonKeyCodes.insert(UInt16(item.keyCode))
            } else {
                logger?.warning(
                    "Failed to register scrolling Carbon hotkey keyCode=\(item.keyCode): status=\(status)",
                    category: "scroll"
                )
            }
        }

        if scrollHotKeyRefs.isEmpty, let handler = scrollHotKeyHandlerRef {
            RemoveEventHandler(handler)
            scrollHotKeyHandlerRef = nil
        }
    }

    nonisolated private func unregisterScrollHotKeys() {
        for ref in scrollHotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        scrollHotKeyRefs.removeAll()
        if let handler = scrollHotKeyHandlerRef {
            RemoveEventHandler(handler)
            scrollHotKeyHandlerRef = nil
        }
    }

    nonisolated private func handleScrollHotKeyEvent(_ eventRef: EventRef) -> OSStatus {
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
              hotKeyID.signature == Self.scrollHotKeySignature,
              let action = ScrollHotKeyID(rawValue: hotKeyID.id) else {
            return OSStatus(eventNotHandledErr)
        }

        Task { @MainActor [weak self] in
            self?.handleScrollHotKeyAction(action)
        }
        return noErr
    }

    private func handleScrollHotKeyAction(_ action: ScrollHotKeyID) {
        guard isActive, !isFinishing else { return }
        switch action {
        case .toggleAutoScrollSpace:
            toggleAutoScroll()
        case .finishReturn, .finishNumpadEnter:
            stopAndFinish()
        case .cancelEscape:
            cancel()
        }
    }

    /// Local fallback when a keyCode could not be intercepted via Carbon `RegisterEventHotKey`.
    private func handleLocalKeyDown(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Bool {
        guard isActive, !isFinishing else { return false }
        guard !registeredCarbonKeyCodes.contains(keyCode) else { return false }
        let relevantModifiers = modifierFlags.intersection([.command, .option, .control])
        guard relevantModifiers.isEmpty else { return false }

        switch keyCode {
        case 49: // Space -> Toggle Auto-Scroll
            toggleAutoScroll()
            return true
        case 36, 76: // Return / Numpad Enter -> Finish
            stopAndFinish()
            return true
        case 53: // Escape -> Cancel
            cancel()
            return true
        default:
            return false
        }
    }

    private func installAutoScrollMouseMonitors() {
        removeAutoScrollMouseMonitors()

        let mouseMask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseMask) { [weak self] event in
            let kind: AutoScrollMouseEventKind = (event.type == .mouseMoved) ? .move : .click
            let location = NSEvent.mouseLocation
            self?.handleMouseActivity(kind: kind, location: location)
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] event in
            let kind: AutoScrollMouseEventKind = (event.type == .mouseMoved) ? .move : .click
            let location = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                self?.handleMouseActivity(kind: kind, location: location)
            }
        }
    }

    private func removeAutoScrollMouseMonitors() {
        if let monitor = localMouseMonitor {
            NSEvent.removeMonitor(monitor)
            localMouseMonitor = nil
        }
        if let monitor = globalMouseMonitor {
            NSEvent.removeMonitor(monitor)
            globalMouseMonitor = nil
        }
    }

    private func handleMouseActivity(kind: AutoScrollMouseEventKind, location: CGPoint) {
        guard isActive, isAutoScrolling, !isFinishing else { return }

        let now = ProcessInfo.processInfo.systemUptime
        switch kind {
        case .click:
            if let barFrame = controlBarPanel?.frame, barFrame.contains(location) {
                // Allow clicking buttons inside the floating control bar directly.
                return
            }
            pauseAutoScroll(userInitiated: true)

        case .move:
            if now < autoScrollWarpGraceUntil {
                autoScrollAnchorMouseLocation = location
                return
            }
            let dx = location.x - autoScrollAnchorMouseLocation.x
            let dy = location.y - autoScrollAnchorMouseLocation.y
            if hypot(dx, dy) >= 6.0 {
                pauseAutoScroll(userInitiated: true)
            }
        }
    }

    private func defaultManualHintText() -> String {
        if AXIsProcessTrusted() && registeredCarbonKeyCodes.count == ScrollHotKeyID.allCases.count {
            return L10n.tr("scroll.hint.space_auto_scroll", languageOverride: activeLanguageOverride)
        }
        return L10n.tr("scroll.hint.no_ax_buttons", languageOverride: activeLanguageOverride)
    }

    private func requestAccessibilitySettings() {
        logger?.info("User requested Accessibility settings from scrolling HUD", category: "scroll")
        if let callback = onRequestAccessibilitySettingsCallback {
            callback()
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Floating HUD Panels

    private func presentHUDPanels(
        for region: DisplayGlobalRect,
        displayID: UInt32,
        layout: DisplayLayoutSnapshot
    ) {
        let displayDescriptor = layout.display(id: displayID)
            ?? layout.primaryOverlapDisplay(for: region)
            ?? layout.primaryDisplay

        let regionAppKit = layout.toAppKit(region)
        let regionRect = CGRect(
            x: regionAppKit.x,
            y: regionAppKit.y,
            width: regionAppKit.width,
            height: regionAppKit.height
        )

        let displayAppKit = displayDescriptor?.appKitFrame ?? AppKitRect(
            x: regionAppKit.x,
            y: regionAppKit.y,
            width: max(regionAppKit.width, 1_280),
            height: max(regionAppKit.height, 800)
        )
        let displayRect = CGRect(
            x: displayAppKit.x,
            y: displayAppKit.y,
            width: displayAppKit.width,
            height: displayAppKit.height
        )
        activeRegionAppKitRect = regionRect
        activeDisplayAppKitRect = displayRect

        // 1. Hollow dashed Liquid Blue border surrounding `region` (completely mouse-transparent).
        let borderOutset: CGFloat = 8
        let borderFrame = regionRect.insetBy(dx: -borderOutset, dy: -borderOutset)
        let bPanel = makeFloatingPanel(frame: borderFrame, ignoresMouseEvents: true, hasShadow: false)
        let bView = ScrollRegionBorderView(
            frame: CGRect(origin: .zero, size: borderFrame.size),
            borderInset: borderOutset
        )
        bView.autoresizingMask = [.width, .height]
        bPanel.contentView = bView
        bPanel.orderFrontRegardless()
        borderPanel = bPanel
        borderView = bView

        // 2. External floating interactive control bar (below or above `region`), dynamically sized.
        let barRootView = ScrollControlBarView(
            model: hudModel,
            onToggleAutoScroll: { [weak self] in self?.toggleAutoScroll() },
            onFinish: { [weak self] in self?.stopAndFinish() },
            onCancel: { [weak self] in self?.cancel() },
            onRequestAccessibilitySettings: { [weak self] in self?.requestAccessibilitySettings() }
        )
        let barHost = FirstMouseHostingView(rootView: barRootView)
        barHost.layoutSubtreeIfNeeded()

        let maxBarWidth = max(320, min(620, displayRect.width - 24))
        let minBarWidth = min(460, maxBarWidth)
        let fittingSize = barHost.fittingSize
        let barWidth = min(maxBarWidth, max(minBarWidth, ceil(fittingSize.width) + 24))
        let barHeight = max(72, ceil(fittingSize.height))
        let barFrame = computeControlBarFrame(width: barWidth, height: barHeight, regionRect: regionRect, displayRect: displayRect)

        let cPanel = makeFloatingPanel(frame: barFrame, ignoresMouseEvents: false, hasShadow: true)
        barHost.frame = CGRect(origin: .zero, size: barFrame.size)
        barHost.autoresizingMask = [.width, .height]
        cPanel.contentView = barHost
        cPanel.orderFrontRegardless()
        controlBarPanel = cPanel
        controlBarHostingView = barHost

        // 3. Sleek side live thumbnail preview panel (~180pt thumbnail width + frame chrome).
        let previewWidth: CGFloat = 196
        let previewHeight = min(
            max(220, min(regionRect.height, 460)),
            max(180, displayRect.height - 96)
        )
        let sideGap: CGFloat = 14

        let previewX: CGFloat
        if regionRect.maxX + sideGap + previewWidth <= displayRect.maxX - 10 {
            previewX = regionRect.maxX + sideGap
        } else if regionRect.minX - sideGap - previewWidth >= displayRect.minX + 10 {
            previewX = regionRect.minX - sideGap - previewWidth
        } else {
            previewX = max(displayRect.minX + 12, displayRect.maxX - previewWidth - 16)
        }

        let rawPreviewY = regionRect.maxY - previewHeight
        let clampedPreviewY = max(
            displayRect.minY + 16,
            min(displayRect.maxY - previewHeight - 16, rawPreviewY)
        )
        let previewFrame = CGRect(
            x: previewX,
            y: clampedPreviewY,
            width: previewWidth,
            height: previewHeight
        )

        let pPanel = makeFloatingPanel(frame: previewFrame, ignoresMouseEvents: true, hasShadow: true)
        let previewRootView = ScrollLivePreviewView(model: hudModel, viewportHeight: previewHeight - 36)
        let previewHost = NSHostingView(rootView: previewRootView)
        previewHost.frame = CGRect(origin: .zero, size: previewFrame.size)
        previewHost.autoresizingMask = [.width, .height]
        pPanel.contentView = previewHost
        pPanel.orderFrontRegardless()
        previewPanel = pPanel
    }

    private func computeControlBarFrame(
        width: CGFloat,
        height: CGFloat,
        regionRect: CGRect,
        displayRect: CGRect
    ) -> CGRect {
        let spacing: CGFloat = 12
        let preferredBarY: CGFloat
        if regionRect.minY - height - spacing >= displayRect.minY + 10 {
            preferredBarY = regionRect.minY - height - spacing
        } else if regionRect.maxY + spacing + height <= displayRect.maxY - 10 {
            preferredBarY = regionRect.maxY + spacing
        } else {
            preferredBarY = displayRect.minY + 18
        }

        let rawBarX = regionRect.midX - width * 0.5
        let clampedBarX = max(
            displayRect.minX + 12,
            min(displayRect.maxX - width - 12, rawBarX)
        )
        return CGRect(x: clampedBarX, y: preferredBarY, width: width, height: height)
    }

    private func updateControlBarFrameIfNeeded() {
        guard let cPanel = controlBarPanel,
              let barHost = controlBarHostingView,
              activeDisplayAppKitRect.width > 0 else {
            return
        }
        barHost.layoutSubtreeIfNeeded()
        let maxBarWidth = max(320, min(620, activeDisplayAppKitRect.width - 24))
        let fitting = barHost.fittingSize
        let targetWidth = min(maxBarWidth, max(cPanel.frame.width, ceil(fitting.width) + 20))
        let targetHeight = max(cPanel.frame.height, ceil(fitting.height))
        guard targetWidth > cPanel.frame.width + 1 || targetHeight > cPanel.frame.height + 1 else {
            return
        }
        let updatedFrame = computeControlBarFrame(
            width: targetWidth,
            height: targetHeight,
            regionRect: activeRegionAppKitRect,
            displayRect: activeDisplayAppKitRect
        )
        cPanel.setFrame(updatedFrame, display: true)
    }

    private func makeFloatingPanel(
        frame: CGRect,
        ignoresMouseEvents: Bool,
        hasShadow: Bool
    ) -> NSPanel {
        let panel = NonActivatingScrollHUDPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = hasShadow
        panel.ignoresMouseEvents = ignoresMouseEvents
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ]
        return panel
    }

    private func collectHUDWindowIDs() -> Set<CGWindowID> {
        var ids = Set<CGWindowID>()
        for panel in [borderPanel, controlBarPanel, previewPanel] {
            if let num = panel?.windowNumber, num > 0 {
                ids.insert(CGWindowID(num))
            }
        }
        return ids
    }

    private func teardown(resetWorker: Bool) {
        sessionGeneration &+= 1
        stopAutoScrollTimer()

        autoFinishTask?.cancel()
        autoFinishTask = nil
        streamStartTask?.cancel()
        streamStartTask = nil

        removeKeyboardControls()
        removeAutoScrollMouseMonitors()

        let activeStream = stream
        let activeBridge = streamBridge
        stream = nil
        streamBridge = nil

        if let activeStream {
            if let activeBridge {
                try? activeStream.removeStreamOutput(activeBridge, type: .screen)
            }
            Task {
                try? await activeStream.stopCapture()
            }
        }

        if resetWorker, let worker = stitchWorker {
            stitchQueue.async {
                worker.resetAndRelease()
            }
        }
        stitchWorker = nil

        borderPanel?.orderOut(nil)
        borderPanel?.contentView = nil
        borderPanel?.close()
        borderPanel = nil
        borderView = nil

        controlBarPanel?.orderOut(nil)
        controlBarPanel?.contentView = nil
        controlBarPanel?.close()
        controlBarPanel = nil
        controlBarHostingView = nil

        previewPanel?.orderOut(nil)
        previewPanel?.contentView = nil
        previewPanel?.close()
        previewPanel = nil

        hudModel.previewImage = nil
        onFinishedCallback = nil
        onCancelledCallback = nil
        onRequestAccessibilitySettingsCallback = nil
        activeDisplayAppKitRect = .zero
        activeRegionAppKitRect = .zero
        isActive = false
        isFinishing = false
    }
}

// MARK: - Private Stitch Worker (Serial Queue Confined)

private final class ScrollStitchWorker: @unchecked Sendable {
    private struct PendingProgressUpdate: @unchecked Sendable {
        let progress: ScrollStitchProgress
        let thumbnailCG: CGImage?
        let visualEpoch: UInt64
    }

    private struct DispatchState: @unchecked Sendable {
        var inFlight: Bool = false
        var pending: PendingProgressUpdate?
    }

    private let session: ScrollStitchSession
    private let dispatchLock = OSAllocatedUnfairLock(initialState: DispatchState())

    // Ping-pong Luma8 scratch buffers prevent per-frame heap allocations & CoW copies while
    // `session` retains the previous frame's Luma8 backing buffer.
    private var lumaScratchA: [UInt8] = []
    private var lumaScratchB: [UInt8] = []
    private var useScratchA: Bool = true

    // Sub-microsecond 16x16 direct BGRA probe filter for stationary 60fps frames.
    private var lastProbeSamples: [UInt32] = []
    private var probeWidth: Int = 0
    private var probeHeight: Int = 0
    private var consecutiveProbeSkips: Int = 0

    private var lastThumbnailTimestamp: TimeInterval = 0
    private var hasEmittedFirstFrame: Bool = false
    private var lastReportedLowConfidence: Bool = false
    private var isStopped: Bool = false
    private var visualProgressEpoch: UInt64 = 0

    init(config: ScrollCaptureConfig) {
        self.session = ScrollStitchSession(config: config)
    }

    func processSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        onProgress: @escaping @MainActor @Sendable (ScrollStitchProgress, CGImage?, UInt64) -> Void
    ) {
        guard !isStopped else { return }

        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete || status == .started else {
            return
        }

        guard let cvPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        // L0 direct BGRA probe filter: skips stationary 60fps duplicate frames in ~1us with 0 allocations.
        // Every 30th consecutive duplicate (or while recovering from low confidence) runs a full Luma verification pass.
        if hasEmittedFirstFrame && !lastReportedLowConfidence && consecutiveProbeSkips < 29 {
            if PixelBufferBridge.isLikelyIdentical(
                cvPixelBuffer: cvPixelBuffer,
                previousProbes: lastProbeSamples,
                expectedWidth: probeWidth,
                expectedHeight: probeHeight
            ) {
                consecutiveProbeSkips += 1
                return
            }
        }
        consecutiveProbeSkips = 0

        let lumaBuffer: PixelBuffer?
        if useScratchA {
            lumaBuffer = PixelBufferBridge.makeLuma8Buffer(from: cvPixelBuffer, into: &lumaScratchA)
        } else {
            lumaBuffer = PixelBufferBridge.makeLuma8Buffer(from: cvPixelBuffer, into: &lumaScratchB)
        }
        guard let luma = lumaBuffer else {
            return
        }

        // Always pass `ignoreBottomOut: true` so raw 60fps stream duplicates never prematurely trip
        // `.bottomReached` — `performAutoScrollTick()`'s stall step counter is the sole authoritative
        // bottom-out detector during live auto-scroll.
        let progress = session.appendFrameWithPrecomputedLuma(
            luma: luma,
            format: .bgra8,
            ignoreBottomOut: true,
            extractStripRows: { startY, height in
                PixelBufferBridge.extractBGRARows(from: cvPixelBuffer, startY: startY, height: height)
            },
            extractFullFrame: {
                let fullHeight = CVPixelBufferGetHeight(cvPixelBuffer)
                return PixelBufferBridge.extractBGRARows(from: cvPixelBuffer, startY: 0, height: fullHeight)
            }
        )

        let isFirstFrame = !hasEmittedFirstFrame && progress.frameCount >= 1
        let didAdvance = progress.lastDeltaY > 0
        let stopTriggered = progress.shouldStopReason != nil
        let lowConfidenceChanged = progress.lowConfidenceWarning != lastReportedLowConfidence

        if isFirstFrame || didAdvance {
            // `session` now retains the current scratch array as `lastFrameLuma`; swap ping-pong slot.
            useScratchA.toggle()
            if let dims = PixelBufferBridge.captureProbeSamples(from: cvPixelBuffer, out: &lastProbeSamples) {
                probeWidth = dims.width
                probeHeight = dims.height
            } else {
                lastProbeSamples.removeAll(keepingCapacity: true)
                probeWidth = 0
                probeHeight = 0
            }
            consecutiveProbeSkips = 0
            visualProgressEpoch &+= 1
            if isFirstFrame {
                hasEmittedFirstFrame = true
            }
        }

        // Skip stationary duplicate frames (`lastDeltaY == 0`) after frame 1 unless a guardrail stop
        // or low-confidence state transition occurred so `@MainActor` is never flooded.
        guard isFirstFrame || didAdvance || stopTriggered || lowConfidenceChanged else {
            return
        }
        lastReportedLowConfidence = progress.lowConfidenceWarning

        let now = ProcessInfo.processInfo.systemUptime
        var thumbnailCG: CGImage?
        let shouldRebuildThumbnail = isFirstFrame
            || stopTriggered
            || (didAdvance && (now - lastThumbnailTimestamp) >= 0.085)
        if shouldRebuildThumbnail {
            if let thumbBuffer = session.buildPreviewThumbnail(maxWidth: 180, maxTailHeight: 900) {
                thumbnailCG = PixelBufferBridge.makeCGImage(from: thumbBuffer)
                lastThumbnailTimestamp = now
            }
        }

        let update = PendingProgressUpdate(
            progress: progress,
            thumbnailCG: thumbnailCG,
            visualEpoch: visualProgressEpoch
        )
        let shouldStartDrain: Bool = dispatchLock.withLock { state in
            let mergedThumb = update.thumbnailCG ?? state.pending?.thumbnailCG
            state.pending = PendingProgressUpdate(
                progress: update.progress,
                thumbnailCG: mergedThumb,
                visualEpoch: update.visualEpoch
            )
            if state.inFlight {
                return false
            }
            state.inFlight = true
            return true
        }

        if shouldStartDrain {
            drainPendingProgress(onProgress: onProgress)
        }
    }

    private func drainPendingProgress(
        onProgress: @escaping @MainActor @Sendable (ScrollStitchProgress, CGImage?, UInt64) -> Void
    ) {
        guard let next = dispatchLock.withLock({ state -> PendingProgressUpdate? in
            if let pending = state.pending {
                state.pending = nil
                return pending
            }
            state.inFlight = false
            return nil
        }) else {
            return
        }

        Task { @MainActor [weak self] in
            onProgress(next.progress, next.thumbnailCG, next.visualEpoch)
            self?.drainPendingProgress(onProgress: onProgress)
        }
    }

    func composeAndRelease() -> CGImage? {
        isStopped = true
        dispatchLock.withLock { state in
            state.pending = nil
        }
        _ = session.markUserFinished()
        let image = PixelBufferBridge.makeOwnedCGImage(from: session)
        session.reset()
        lumaScratchA.removeAll(keepingCapacity: false)
        lumaScratchB.removeAll(keepingCapacity: false)
        lastProbeSamples.removeAll(keepingCapacity: false)
        probeWidth = 0
        probeHeight = 0
        consecutiveProbeSkips = 0
        return image
    }

    func resetAndRelease() {
        isStopped = true
        dispatchLock.withLock { state in
            state.pending = nil
        }
        session.reset()
        lumaScratchA.removeAll(keepingCapacity: false)
        lumaScratchB.removeAll(keepingCapacity: false)
        lastProbeSamples.removeAll(keepingCapacity: false)
        probeWidth = 0
        probeHeight = 0
        consecutiveProbeSkips = 0
    }
}

// MARK: - SCStream Output & Delegate Bridge

private final class ScrollStreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let onSampleBuffer: @Sendable (CMSampleBuffer) -> Void
    private let onStreamStopped: @Sendable (Error) -> Void

    init(
        onSampleBuffer: @escaping @Sendable (CMSampleBuffer) -> Void,
        onStreamStopped: @escaping @Sendable (Error) -> Void
    ) {
        self.onSampleBuffer = onSampleBuffer
        self.onStreamStopped = onStreamStopped
        super.init()
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        onSampleBuffer(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamStopped(error)
    }
}

// MARK: - HUD Panel & Border Drawing Helpers

private final class NonActivatingScrollHUDPanel: NSPanel {
    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

private final class ScrollRegionBorderView: NSView {
    private let borderInset: CGFloat
    private var state: ScrollCaptureHUDState = .manualReady

    init(frame frameRect: NSRect, borderInset: CGFloat) {
        self.borderInset = borderInset
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateState(_ newState: ScrollCaptureHUDState) {
        guard state != newState else { return }
        state = newState
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()

        let accentColor: NSColor
        let bracketColor: NSColor
        switch state {
        case .manualReady:
            accentColor = NSColor(srgbRed: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0, alpha: 0.96) // Apple Liquid Blue #0A84FF
            bracketColor = NSColor(srgbRed: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0, alpha: 1.0) // Sky Cyan #38BDF8
        case .autoScrolling:
            accentColor = NSColor(srgbRed: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0, alpha: 1.0) // Sky Cyan #38BDF8
            bracketColor = NSColor(srgbRed: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0) // Apple Liquid Blue #0A84FF
        case .paused:
            accentColor = NSColor(srgbRed: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0, alpha: 0.90)
            bracketColor = accentColor
        case .lowConfidence, .limitReached:
            accentColor = NSColor(srgbRed: 255.0 / 255.0, green: 159.0 / 255.0, blue: 10.0 / 255.0, alpha: 0.96) // Apple Amber #FF9F0A
            bracketColor = accentColor
        case .bottomReached:
            accentColor = NSColor(srgbRed: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0, alpha: 0.98) // Apple Green #30D158
            bracketColor = accentColor
        case .compositing:
            accentColor = NSColor(srgbRed: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0, alpha: 0.78) // Sky Cyan #38BDF8
            bracketColor = accentColor
        }

        let backingGraphite = NSColor(
            srgbRed: 17.0 / 255.0,
            green: 19.0 / 255.0,
            blue: 24.0 / 255.0,
            alpha: 0.78
        ) // Deep Graphite #111318

        // Keep stroke strictly outside the inner capture rectangle.
        let strokeRect = bounds.insetBy(dx: max(2, borderInset - 2.5), dy: max(2, borderInset - 2.5))
        guard strokeRect.width > 4, strokeRect.height > 4 else { return }

        // Soft outer Liquid Blue / accent glow halo.
        let glowPath = NSBezierPath(roundedRect: strokeRect, xRadius: 5, yRadius: 5)
        glowPath.lineWidth = 5.0
        accentColor.withAlphaComponent(0.24).setStroke()
        glowPath.stroke()

        // High-contrast Deep Graphite backing stroke so the dashed accent border stands out on pure white and dark backgrounds.
        let backingPath = NSBezierPath(roundedRect: strokeRect, xRadius: 4, yRadius: 4)
        backingPath.lineWidth = 3.6
        backingGraphite.setStroke()
        backingPath.stroke()

        // Crisp dashed Liquid Blue / Sky Cyan border.
        let dashedPath = NSBezierPath(roundedRect: strokeRect, xRadius: 4, yRadius: 4)
        dashedPath.lineWidth = 2.0
        dashedPath.lineCapStyle = .round
        let pattern: [CGFloat] = [7.0, 5.0]
        dashedPath.setLineDash(pattern, count: pattern.count, phase: 0)
        accentColor.setStroke()
        dashedPath.stroke()

        // Sleek rounded L-brackets for sharp visual alignment (dual-stroke for contrast on any background).
        let cornerLen = min(15.0, min(strokeRect.width, strokeRect.height) * 0.25)
        let r = min(4.0, cornerLen * 0.45)
        let k = r * 0.447715
        let corners = NSBezierPath()
        corners.lineCapStyle = .round
        corners.lineJoinStyle = .round

        // Bottom-left
        corners.move(to: NSPoint(x: strokeRect.minX, y: strokeRect.minY + cornerLen))
        corners.line(to: NSPoint(x: strokeRect.minX, y: strokeRect.minY + r))
        corners.curve(
            to: NSPoint(x: strokeRect.minX + r, y: strokeRect.minY),
            controlPoint1: NSPoint(x: strokeRect.minX, y: strokeRect.minY + k),
            controlPoint2: NSPoint(x: strokeRect.minX + k, y: strokeRect.minY)
        )
        corners.line(to: NSPoint(x: strokeRect.minX + cornerLen, y: strokeRect.minY))

        // Bottom-right
        corners.move(to: NSPoint(x: strokeRect.maxX - cornerLen, y: strokeRect.minY))
        corners.line(to: NSPoint(x: strokeRect.maxX - r, y: strokeRect.minY))
        corners.curve(
            to: NSPoint(x: strokeRect.maxX, y: strokeRect.minY + r),
            controlPoint1: NSPoint(x: strokeRect.maxX - k, y: strokeRect.minY),
            controlPoint2: NSPoint(x: strokeRect.maxX, y: strokeRect.minY + k)
        )
        corners.line(to: NSPoint(x: strokeRect.maxX, y: strokeRect.minY + cornerLen))

        // Top-left
        corners.move(to: NSPoint(x: strokeRect.minX, y: strokeRect.maxY - cornerLen))
        corners.line(to: NSPoint(x: strokeRect.minX, y: strokeRect.maxY - r))
        corners.curve(
            to: NSPoint(x: strokeRect.minX + r, y: strokeRect.maxY),
            controlPoint1: NSPoint(x: strokeRect.minX, y: strokeRect.maxY - k),
            controlPoint2: NSPoint(x: strokeRect.minX + k, y: strokeRect.maxY)
        )
        corners.line(to: NSPoint(x: strokeRect.minX + cornerLen, y: strokeRect.maxY))

        // Top-right
        corners.move(to: NSPoint(x: strokeRect.maxX - cornerLen, y: strokeRect.maxY))
        corners.line(to: NSPoint(x: strokeRect.maxX - r, y: strokeRect.maxY))
        corners.curve(
            to: NSPoint(x: strokeRect.maxX, y: strokeRect.maxY - r),
            controlPoint1: NSPoint(x: strokeRect.maxX - k, y: strokeRect.maxY),
            controlPoint2: NSPoint(x: strokeRect.maxX, y: strokeRect.maxY - k)
        )
        corners.line(to: NSPoint(x: strokeRect.maxX, y: strokeRect.maxY - cornerLen))

        corners.lineWidth = 4.2
        backingGraphite.setStroke()
        corners.stroke()

        corners.lineWidth = 2.4
        bracketColor.setStroke()
        corners.stroke()
    }
}

// MARK: - HUD ViewModel & SwiftUI Views

@MainActor
private final class ScrollHUDViewModel: ObservableObject {
    @Published var status: ScrollCaptureHUDState = .manualReady
    @Published var isAutoScrolling: Bool = false
    @Published var frameCount: Int = 0
    @Published var totalHeightPixels: Int = 0
    @Published var estimatedMemoryMB: Double = 0
    @Published var hasStickyExclusions: Bool = false
    @Published var showNoAccessibilityHint: Bool = false
    @Published var languageOverride: String?
    @Published var hintText: String = L10n.tr("scroll.hint.space_auto_scroll")
    @Published var previewImage: NSImage?

    func reset(
        initialHeightPixels: Int,
        languageOverride: String?,
        initialHintText: String
    ) {
        self.languageOverride = languageOverride
        status = .manualReady
        isAutoScrolling = false
        frameCount = 0
        totalHeightPixels = max(0, initialHeightPixels)
        estimatedMemoryMB = 0
        hasStickyExclusions = false
        showNoAccessibilityHint = false
        hintText = initialHintText
        previewImage = nil
    }
}

private struct ScrollControlBarView: View {
    @ObservedObject var model: ScrollHUDViewModel
    let onToggleAutoScroll: () -> Void
    let onFinish: () -> Void
    let onCancel: () -> Void
    let onRequestAccessibilitySettings: () -> Void

    private static let graphiteGlassWash = Color(red: 18.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0).opacity(0.52)
    private static let deepGraphiteInk = Color(red: 17.0 / 255.0, green: 19.0 / 255.0, blue: 24.0 / 255.0) // #111318
    private static let liquidBlue = Color(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0) // #0A84FF
    private static let liquidBlueBright = Color(red: 30.0 / 255.0, green: 144.0 / 255.0, blue: 255.0 / 255.0) // #1E90FF
    private static let liquidBlueDeep = Color(red: 0.0 / 255.0, green: 102.0 / 255.0, blue: 230.0 / 255.0) // #0066E6
    private static let skyCyan = Color(red: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0) // #38BDF8
    private static let amber = Color(red: 255.0 / 255.0, green: 159.0 / 255.0, blue: 10.0 / 255.0) // #FF9F0A
    private static let amberBadgeFill = Color(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0) // #B45309 (>= 5.0:1 with white)
    private static let emeraldBadgeFill = Color(red: 21.0 / 255.0, green: 128.0 / 255.0, blue: 61.0 / 255.0) // #15803D (>= 5.0:1 with white)
    private static let emeraldBright = Color(red: 74.0 / 255.0, green: 222.0 / 255.0, blue: 128.0 / 255.0) // #4ADE80
    private static let secondaryGlassFill = Color.white.opacity(0.14)

    private var liquidBlueGradient: LinearGradient {
        LinearGradient(
            colors: [Self.liquidBlueBright, Self.liquidBlue, Self.liquidBlueDeep],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var glassSpecularRim: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.34),
                Color.white.opacity(0.18),
                Color.white.opacity(0.10)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var pillSpecularRim: LinearGradient {
        LinearGradient(
            colors: [Color.white.opacity(0.36), Color.white.opacity(0.10)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        let containerShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                statusBadge

                Text(counterSummary)
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.88))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 6)

                Button(action: onToggleAutoScroll) {
                    HStack(spacing: 5) {
                        Image(systemName: model.isAutoScrolling ? "pause.fill" : "arrow.down.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(autoScrollButtonTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                        Text("Space")
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(Color.white.opacity(model.isAutoScrolling ? 0.22 : 0.16))
                            )
                    }
                    .foregroundStyle(Color.white)
                    .shadow(color: Color.black.opacity(model.isAutoScrolling ? 0.20 : 0.0), radius: 1, x: 0, y: 0.5)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Group {
                            if model.isAutoScrolling {
                                Capsule()
                                    .fill(liquidBlueGradient)
                                    .overlay(Capsule().strokeBorder(pillSpecularRim, lineWidth: 0.75))
                            } else {
                                Capsule()
                                    .fill(Self.secondaryGlassFill)
                                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75))
                            }
                        }
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
                .disabled(model.status == .compositing)

                Button(action: onFinish) {
                    HStack(spacing: 4) {
                        Text(L10n.tr("scroll.action.done", languageOverride: model.languageOverride))
                            .font(.system(size: 11.5, weight: .semibold))
                            .lineLimit(1)
                        Text("↵")
                            .font(.system(size: 10.5, weight: .bold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.white)
                    .shadow(color: Color.black.opacity(0.20), radius: 1, x: 0, y: 0.5)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(liquidBlueGradient)
                            .overlay(Capsule().strokeBorder(pillSpecularRim, lineWidth: 0.75))
                    )
                    .shadow(color: Self.liquidBlue.opacity(0.30), radius: 4, x: 0, y: 1.5)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.plain)
                .disabled(model.status == .compositing)

                Button(action: onCancel) {
                    Text(L10n.tr("scroll.action.cancel", languageOverride: model.languageOverride) + " (Esc)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(
                            Capsule()
                                .fill(Self.secondaryGlassFill)
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
                        )
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                Image(systemName: model.showNoAccessibilityHint || model.status == .lowConfidence
                    ? "exclamationmark.triangle.fill"
                    : "info.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(model.showNoAccessibilityHint || model.status == .lowConfidence
                        ? Self.amber
                        : Self.skyCyan.opacity(0.92))
                Text(model.hintText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(model.showNoAccessibilityHint || model.status == .lowConfidence
                        ? Color(red: 1.0, green: 214.0 / 255.0, blue: 102.0 / 255.0)
                        : Color.white.opacity(0.80))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if model.showNoAccessibilityHint {
                    Button(action: onRequestAccessibilitySettings) {
                        Text(L10n.tr("scroll.action.grant_ax", languageOverride: model.languageOverride))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Self.deepGraphiteInk)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(Capsule().fill(Self.amber))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                containerShape.fill(.ultraThinMaterial)
                containerShape.fill(Self.graphiteGlassWash)
                containerShape.fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.09), Color.white.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            }
        )
        .clipShape(containerShape)
        .overlay(containerShape.strokeBorder(glassSpecularRim, lineWidth: 1.0))
        .environment(\.colorScheme, .dark)
    }

    private var statusBadge: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 6.5, height: 6.5)
                .shadow(color: statusDotColor.opacity(0.65), radius: 2, x: 0, y: 0)
            Text(statusLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white)
                .shadow(color: Color.black.opacity(0.18), radius: 0.75, x: 0, y: 0.5)
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(statusBadgeBackground)
        .overlay(Capsule().strokeBorder(pillSpecularRim, lineWidth: 0.75))
    }

    @ViewBuilder
    private var statusBadgeBackground: some View {
        switch model.status {
        case .manualReady, .autoScrolling, .compositing:
            Capsule().fill(liquidBlueGradient)
        case .paused:
            Capsule().fill(Self.secondaryGlassFill)
        case .lowConfidence, .limitReached:
            Capsule().fill(Self.amberBadgeFill)
        case .bottomReached:
            Capsule().fill(Self.emeraldBadgeFill)
        }
    }

    private var statusDotColor: Color {
        switch model.status {
        case .manualReady: return .white
        case .autoScrolling: return Self.skyCyan
        case .paused: return Color(red: 203.0 / 255.0, green: 213.0 / 255.0, blue: 225.0 / 255.0)
        case .lowConfidence, .limitReached: return Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0)
        case .bottomReached: return Self.emeraldBright
        case .compositing: return .white
        }
    }

    private var statusLabel: String {
        switch model.status {
        case .manualReady:
            return L10n.tr("scroll.badge.manual", languageOverride: model.languageOverride)
        case .autoScrolling:
            return L10n.tr("scroll.badge.auto", languageOverride: model.languageOverride)
        case .paused:
            return L10n.tr("scroll.badge.paused", languageOverride: model.languageOverride)
        case .lowConfidence:
            return L10n.tr("scroll.badge.low_texture", languageOverride: model.languageOverride)
        case .bottomReached:
            return L10n.tr("scroll.badge.bottom", languageOverride: model.languageOverride)
        case .limitReached:
            return L10n.tr("scroll.badge.limit", languageOverride: model.languageOverride)
        case .compositing:
            return L10n.tr("scroll.badge.compositing", languageOverride: model.languageOverride)
        }
    }

    private var autoScrollButtonTitle: String {
        if model.isAutoScrolling {
            return L10n.tr("scroll.action.pause", languageOverride: model.languageOverride)
        }
        if model.status == .paused {
            return L10n.tr("scroll.action.resume", languageOverride: model.languageOverride)
        }
        return L10n.tr("scroll.action.auto_scroll", languageOverride: model.languageOverride)
    }

    private var counterSummary: String {
        L10n.format(
            "scroll.counter.summary",
            languageOverride: model.languageOverride,
            model.totalHeightPixels,
            model.frameCount
        )
    }
}

private struct ScrollLivePreviewView: View {
    @ObservedObject var model: ScrollHUDViewModel
    let viewportHeight: CGFloat

    private static let graphiteGlassWash = Color(red: 18.0 / 255.0, green: 22.0 / 255.0, blue: 32.0 / 255.0).opacity(0.52)
    private static let liquidBlue = Color(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0) // #0A84FF
    private static let liquidBlueBright = Color(red: 30.0 / 255.0, green: 144.0 / 255.0, blue: 255.0 / 255.0) // #1E90FF
    private static let liquidBlueDeep = Color(red: 0.0 / 255.0, green: 102.0 / 255.0, blue: 230.0 / 255.0) // #0066E6
    private static let skyCyan = Color(red: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0) // #38BDF8

    private var liquidBlueGradient: LinearGradient {
        LinearGradient(
            colors: [Self.liquidBlueBright, Self.liquidBlue, Self.liquidBlueDeep],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var glassSpecularRim: LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(0.34),
                Color.white.opacity(0.18),
                Color.white.opacity(0.10)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let innerShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let effectiveViewportHeight = max(92, viewportHeight - 26)

        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Circle()
                    .fill(model.isAutoScrolling ? Self.skyCyan : Self.liquidBlue)
                    .frame(width: 6.5, height: 6.5)
                    .shadow(color: (model.isAutoScrolling ? Self.skyCyan : Self.liquidBlue).opacity(0.75), radius: 2.5, x: 0, y: 0)
                Text(L10n.tr("scroll.title", languageOverride: model.languageOverride))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if model.frameCount > 0 {
                    Text("#\(model.frameCount)")
                        .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.78))
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                }
            }

            ZStack(alignment: .bottom) {
                innerShape
                    .fill(Color(red: 10.0 / 255.0, green: 12.0 / 255.0, blue: 18.0 / 255.0).opacity(0.45))

                if let image = model.previewImage {
                    let naturalW = max(1.0, image.size.width)
                    let naturalH = max(1.0, image.size.height)
                    let scaledHeight = 180.0 * (naturalH / naturalW)
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: 180, height: scaledHeight)
                        .frame(width: 180, height: min(scaledHeight, effectiveViewportHeight), alignment: .bottom)
                        .clipped()
                } else {
                    VStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: 180, height: effectiveViewportHeight)
            .clipShape(innerShape)
            .overlay(
                innerShape
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.24), radius: 4, x: 0, y: 2)

            HStack(spacing: 5) {
                Image(systemName: "arrow.up.and.down")
                    .font(.system(size: 9.0, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.90))
                Text("\(model.totalHeightPixels) px")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.white)
                    .shadow(color: Color.black.opacity(0.18), radius: 0.75, x: 0, y: 0.5)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(liquidBlueGradient)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.36), Color.white.opacity(0.10)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                    )
            )
            .shadow(color: Self.liquidBlue.opacity(0.28), radius: 4, x: 0, y: 1.5)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                cardShape.fill(.ultraThinMaterial)
                cardShape.fill(Self.graphiteGlassWash)
                cardShape.fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.09), Color.white.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            }
        )
        .clipShape(cardShape)
        .overlay(cardShape.strokeBorder(glassSpecularRim, lineWidth: 1.0))
        .environment(\.colorScheme, .dark)
    }
}
