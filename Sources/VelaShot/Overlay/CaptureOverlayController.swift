import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import VelaShotCore

/// Presentation mode of the full-screen capture overlay.
public enum OverlayMode: Equatable, Sendable {
    case standardCapture
    case scrollRegionSelection
    case ocrRegionSelection
}

/// Terminal action selected by the user from the capture overlay.
public enum OverlayCompletionAction: Equatable, Sendable {
    case copy
    case save
    case pin
    case openEditor
    case openBackdropEditor
    case startScroll
    case runOCR
}

/// Result delivered to the coordinator when a capture overlay completes.
public struct OverlayCaptureResult {
    public let image: CGImage
    public let sourceDisplayID: UInt32
    public let sourceGlobalRect: DisplayGlobalRect
    public let captureScale: Double
    public let annotations: [AnnotationElement]
    public let sourceAppName: String?
    public let action: OverlayCompletionAction
    public let downscaleTo1x: Bool

    public init(
        image: CGImage,
        sourceDisplayID: UInt32,
        sourceGlobalRect: DisplayGlobalRect,
        captureScale: Double,
        annotations: [AnnotationElement],
        sourceAppName: String?,
        action: OverlayCompletionAction,
        downscaleTo1x: Bool
    ) {
        self.image = image
        self.sourceDisplayID = sourceDisplayID
        self.sourceGlobalRect = sourceGlobalRect
        self.captureScale = captureScale > 0 ? captureScale : 1.0
        self.annotations = annotations
        self.sourceAppName = sourceAppName
        self.action = action
        self.downscaleTo1x = downscaleTo1x
    }
}

/// Bounded in-memory LRU history item storing ONLY the cropped capture result & geometry (never full-screen frames).
public struct CaptureHistoryEntry {
    public let globalRect: DisplayGlobalRect
    public let displayID: UInt32
    public let scale: Double
    public let croppedImage: CGImage
    public let annotations: [AnnotationElement]
    public let estimatedBytes: Int
    public let capturedAt: Date

    public init(
        globalRect: DisplayGlobalRect,
        displayID: UInt32,
        scale: Double,
        croppedImage: CGImage,
        annotations: [AnnotationElement],
        estimatedBytes: Int,
        capturedAt: Date = Date()
    ) {
        self.globalRect = globalRect
        self.displayID = displayID
        self.scale = scale > 0 ? scale : 1.0
        self.croppedImage = croppedImage
        self.annotations = annotations
        self.estimatedBytes = max(0, estimatedBytes)
        self.capturedAt = capturedAt
    }
}

/// Multi-display frozen screen capture overlay, pixel magnifier/color picker, Screen Pixel Ruler,
/// Shift multi-window selector, Snipaste-style in-place annotation toolbar, and delay countdown HUD controller.
@MainActor
public final class CaptureOverlayController {
    private struct UncheckedAXDetectorBox: @unchecked Sendable {
        let detect: (Point2D, pid_t?) -> DisplayGlobalRect?
    }

    private struct UncheckedAXHierarchyBox: @unchecked Sendable {
        let detect: (Point2D, pid_t?, DisplayGlobalRect?) -> [DisplayGlobalRect]
    }

    private struct UncheckedAXPrescanBox: @unchecked Sendable {
        let prescan: (pid_t, DisplayGlobalRect) -> [DisplayGlobalRect]
    }

    private struct PendingAXQuery {
        let globalPoint: Point2D
        let localPoint: Point2D
        let displayID: UInt32
        let windowID: CGWindowID
        let ownerPID: pid_t?
        let windowGlobalRect: DisplayGlobalRect?
    }

    // MARK: - Public Properties & Injected Callbacks

    public private(set) var isActive: Bool = false
    public private(set) var lastSelectionRect: DisplayGlobalRect?

    public var onCaptureIndependentWindow: ((CGWindowID, Bool, CaptureSnapshot?) async throws -> (CGImage, Double)?)?
    public var onCaptureMultiWindows: (([CGWindowID], DisplayGlobalRect, CaptureSnapshot?) async throws -> (CGImage, Double)?)?
    public var onDetectAXElementRect: ((Point2D, pid_t?) -> DisplayGlobalRect?)?
    public var onDetectAXHierarchy: ((Point2D, pid_t?, DisplayGlobalRect?) -> [DisplayGlobalRect])?
    public var onPrescanAXWindow: ((pid_t, DisplayGlobalRect) -> [DisplayGlobalRect])?
    public var onColorCopied: ((String) -> Void)?

    // MARK: - Active Session State (Released Immediately on dismiss())

    private var currentSnapshot: CaptureSnapshot?
    private var sortedWindows: [WindowCandidate] = []
    private var currentMode: OverlayMode = .standardCapture
    fileprivate var currentConfig: ShotConfig = ShotConfig()
    private var onCompleteCallback: (@MainActor (OverlayCaptureResult) -> Void)?
    private var onCancelCallback: (@MainActor () -> Void)?

    private var overlayPanels: [OverlayPanel] = []
    private var displayViews: [UInt32: OverlayDisplayView] = [:]
    private var pooledPanelsByDisplayID: [UInt32: (panel: OverlayPanel, view: OverlayDisplayView)] = [:]
    private var poolInvalidatedDuringSession: Bool = false
    private var activeDisplayID: UInt32?
    private var isCompleting: Bool = false
    private var previousFrontmostApp: NSRunningApplication?

    // Monotonic session generation & tracked async tasks to prevent stale/racy callbacks.
    private var sessionGeneration: UInt64 = 0
    private var countdownFireTask: Task<Void, Never>?
    private var completionTask: Task<Void, Never>?

    // Dedicated background queues: interactive point-hierarchy probes (~12ms coalesced) stay completely
    // isolated from shallow window BFS pre-scans so hover refinement never queues behind tree scans.
    private let axQueryQueue = DispatchQueue(label: "app.velacloud.velashot.overlay.ax", qos: .userInteractive)
    private let axPrescanQueue = DispatchQueue(label: "app.velacloud.velashot.overlay.ax.prescan", qos: .userInitiated)
    private var axInFlight: Bool = false
    private var axLastDispatchUptime: TimeInterval = 0
    private var axThrottleTask: Task<Void, Never>?
    private var axPendingQuery: PendingAXQuery?
    private var axQueryGeneration: UInt64 = 0
    private var axPrescanGeneration: UInt64 = 0
    private var prescannedGlobalWindowIDs: Set<CGWindowID> = []

    // Shared overlay preferences across displays in a session
    fileprivate var currentColorFormat: ColorFormat = .hex
    fileprivate var downscaleTo1x: Bool = false
    fileprivate var includeWindowShadowOverride: Bool = false
    fileprivate var preferFullWindowHover: Bool = false

    // Cross-display multi-window selection hoisted to controller so Shift+Click works across monitors.
    fileprivate var selectedWindowIDs: [CGWindowID] = []

    // Remember last-used annotation styling across captures within the session.
    fileprivate var lastUsedColor: RGBA8Color = RGBA8Color(hex: 0xFF3B30)
    fileprivate var lastUsedStrokeWidth: Double = 3.0
    fileprivate var lastUsedFontSize: Double = 16.0
    fileprivate var lastUsedFilled: Bool = false
    fileprivate var lastUsedIntensity: Double = 0.65

    // Bounded LRU capture history (stores ONLY cropped results + geometry, capped by count & memory budget)
    private var historyEntries: [CaptureHistoryEntry] = []
    private var historyTotalBytes: Int = 0
    fileprivate var historyCursor: Int?

    // Delay countdown HUD state
    private var countdownPanel: OverlayPanel?
    private var countdownView: DelayCountdownHUDView?
    private var countdownTimer: Timer?
    private var countdownRemaining: Int = 0
    private var countdownFireCallback: (@MainActor () -> Void)?
    private var countdownCancelCallback: (@MainActor () -> Void)?
    private nonisolated(unsafe) var countdownKeyMonitor: Any?
    private nonisolated(unsafe) var overlayKeyMonitor: Any?
    private nonisolated(unsafe) var screenParametersObserver: NSObjectProtocol?
    private nonisolated(unsafe) var appTerminateObserver: NSObjectProtocol?
    fileprivate var lastPointerUpUptime: TimeInterval?

    private static var overlayWindowLevel: NSWindow.Level {
        // Above menu bar (.statusWindow = 25), Dock, and floating app windows while staying below IME candidate windows (.popUpMenu = 101) and HUD toasts (102).
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.popUpMenuWindow)) - 1)
    }

    public init() {
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.invalidatePanelPool()
            }
        }
        appTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.teardownAndPurgePool()
            }
        }
    }

    deinit {
        if let observer = screenParametersObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = appTerminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let monitor = countdownKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = overlayKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Public Presentation API

    public func present(
        snapshot: CaptureSnapshot,
        mode: OverlayMode,
        config: ShotConfig,
        initialSelection: DisplayGlobalRect? = nil,
        onComplete: @escaping @MainActor (OverlayCaptureResult) -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        dismiss()

        guard !snapshot.displayFrames.isEmpty else {
            onCancel()
            return
        }

        // Capture previously active app BEFORE activating VelaShot so scrolling capture can restore scroll focus cleanly.
        let frontApp = NSWorkspace.shared.frontmostApplication
        if let frontApp, frontApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousFrontmostApp = frontApp
        } else {
            previousFrontmostApp = nil
        }

        sessionGeneration &+= 1
        currentSnapshot = snapshot
        sortedWindows = snapshot.windows.sorted(by: { $0.zOrder < $1.zOrder })
        currentMode = mode
        currentConfig = config
        currentColorFormat = config.defaultColorFormat
        downscaleTo1x = config.downscaleRetinaTo1x
        includeWindowShadowOverride = (config.windowCaptureStyle == .roundedWithShadow)
        preferFullWindowHover = false
        selectedWindowIDs.removeAll()
        prescannedGlobalWindowIDs.removeAll()
        onCompleteCallback = onComplete
        onCancelCallback = onCancel
        historyCursor = nil
        lastPointerUpUptime = nil
        isCompleting = false
        isActive = true

        let mouseAppKit = NSEvent.mouseLocation
        let mouseGlobal = snapshot.layout.toGlobalPoint(Point2D(x: mouseAppKit.x, y: mouseAppKit.y))
        let initialFocusDisplayID =
            (initialSelection.flatMap { snapshot.layout.primaryOverlapDisplay(for: $0)?.id })
            ?? snapshot.layout.display(containing: mouseGlobal)?.id
            ?? snapshot.displayFrames.first?.displayID
        activeDisplayID = initialFocusDisplayID

        // Request activation BEFORE ordering overlay panels so macOS 15+ WindowServer never orders panels beneath the active app.
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate(ignoringOtherApps: true)

        poolInvalidatedDuringSession = false

        for frame in snapshot.displayFrames {
            let appKitRect = frame.descriptor.appKitFrame
            let nsRect = NSRect(
                x: appKitRect.x,
                y: appKitRect.y,
                width: appKitRect.width,
                height: appKitRect.height
            )

            let panel: OverlayPanel
            let view: OverlayDisplayView
            if let pooled = pooledPanelsByDisplayID.removeValue(forKey: frame.displayID) {
                panel = pooled.panel
                view = pooled.view
                panel.level = Self.overlayWindowLevel
                panel.setFrame(nsRect, display: false)
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                panel.isOpaque = true
                panel.backgroundColor = .clear
                panel.hasShadow = false
                panel.hidesOnDeactivate = false
                panel.acceptsMouseMovedEvents = true
                panel.ignoresMouseEvents = false
                view.reconfigure(
                    frame: NSRect(origin: .zero, size: nsRect.size),
                    descriptor: frame.descriptor,
                    displayImage: frame.image,
                    mode: mode,
                    controller: self
                )
                if panel.contentView !== view {
                    panel.contentView = view
                }
            } else {
                let freshPanel = OverlayPanel(
                    contentRect: nsRect,
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                freshPanel.isReleasedWhenClosed = false
                freshPanel.level = Self.overlayWindowLevel
                // Re-apply full display frame AFTER raising window level without forcing an empty pre-draw.
                freshPanel.setFrame(nsRect, display: false)
                freshPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                freshPanel.isOpaque = true
                freshPanel.backgroundColor = .clear
                freshPanel.hasShadow = false
                freshPanel.hidesOnDeactivate = false
                freshPanel.acceptsMouseMovedEvents = true
                freshPanel.ignoresMouseEvents = false

                let freshView = OverlayDisplayView(
                    frame: NSRect(origin: .zero, size: nsRect.size),
                    descriptor: frame.descriptor,
                    displayImage: frame.image,
                    mode: mode,
                    controller: self
                )
                freshPanel.contentView = freshView
                panel = freshPanel
                view = freshView
            }

            overlayPanels.append(panel)
            displayViews[frame.displayID] = view

            if let initialSelection, frame.displayID == initialFocusDisplayID {
                let clipped = initialSelection.standardized.rawRect.intersection(frame.descriptor.globalFrame.rawRect)
                if !clipped.isEmpty {
                    let localRect = Rect2D(
                        x: clipped.x - frame.descriptor.globalFrame.x,
                        y: clipped.y - frame.descriptor.globalFrame.y,
                        width: clipped.width,
                        height: clipped.height
                    )
                    view.applyExternalSelection(
                        localRect: localRect,
                        annotations: [],
                        bannerText: nil,
                        historyImage: nil,
                        historyScale: nil
                    )
                }
            } else if initialSelection == nil, frame.displayID == initialFocusDisplayID {
                // Frame-0 instant lock: highlight the window under the cursor, position crosshairs,
                // badge, and magnifier BEFORE ordering the panel front so immediate clicks always work.
                let initialLocal = Point2D(
                    x: max(0.0, min(frame.descriptor.globalFrame.width, mouseGlobal.x - frame.descriptor.globalFrame.x)),
                    y: max(0.0, min(frame.descriptor.globalFrame.height, mouseGlobal.y - frame.descriptor.globalFrame.y))
                )
                view.applyInitialCursorHover(at: initialLocal)
            }

            panel.orderFrontRegardless()
        }

        // Purge any unused pooled panels for displays that are no longer online.
        if !pooledPanelsByDisplayID.isEmpty {
            for (_, stale) in pooledPanelsByDisplayID {
                stale.view.releaseAllResources(preserveForPool: false)
                stale.panel.orderOut(nil)
                stale.panel.contentView = nil
                stale.panel.close()
            }
            pooledPanelsByDisplayID.removeAll()
        }

        if let focusID = initialFocusDisplayID,
           let panel = panel(for: focusID),
           let view = displayViews[focusID] {
            panel.orderFrontRegardless()
            panel.makeKey()
            panel.makeFirstResponder(view)

            if initialSelection == nil {
                prescanVisibleWindows(on: focusID, prioritizing: view.currentHoveredWindowID)
            }

            let expectedGen = sessionGeneration
            // Re-assert key window + first responder once WindowServer finishes async activation from another app.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isActive, self.sessionGeneration == expectedGen else { return }
                if !NSApp.isActive {
                    NSRunningApplication.current.activate(options: [.activateAllWindows])
                    NSApp.activate(ignoringOtherApps: true)
                }
                if let p = self.panel(for: focusID), let v = self.displayViews[focusID] {
                    p.orderFrontRegardless()
                    p.makeKey()
                    if p.firstResponder == nil || p.firstResponder === p {
                        p.makeFirstResponder(v)
                    }
                }
            }

            // Pre-warm the floating toolbar lazily off the critical presentation path so finishing
            // the first selection drag displays the toolbar in < 1ms without Auto Layout construction hitch.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
                guard let self, self.isActive, self.sessionGeneration == expectedGen else { return }
                self.displayViews[focusID]?.prewarmFloatingToolbarIfNeeded()
            }
        }

        installOverlayKeyMonitor()
    }

    /// Presents a centered translucent countdown HUD (`Esc` or Cancel button cancels cleanly) before firing `onFire`.
    public func presentDelayCountdown(
        seconds: Int,
        onFire: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void
    ) {
        dismiss()

        let safeSeconds = max(0, seconds)
        guard safeSeconds > 0 else {
            onFire()
            return
        }

        sessionGeneration &+= 1
        isActive = true
        countdownRemaining = safeSeconds
        countdownFireCallback = onFire
        countdownCancelCallback = onCancel

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let screenFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let hudSize = NSSize(width: 256, height: 164)
        let hudRect = NSRect(
            x: screenFrame.midX - hudSize.width * 0.5,
            y: screenFrame.midY - hudSize.height * 0.5,
            width: hudSize.width,
            height: hudSize.height
        )

        let panel = OverlayPanel(
            contentRect: hudRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = Self.overlayWindowLevel
        panel.setFrame(hudRect, display: true)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false

        let hudView = DelayCountdownHUDView(
            frame: NSRect(origin: .zero, size: hudSize),
            languageOverride: currentConfig.languageOverride
        )
        hudView.update(secondsRemaining: safeSeconds)
        hudView.onEscapePressed = { [weak self] in
            self?.cancelDelayCountdown()
        }
        panel.contentView = hudView
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(hudView)

        countdownPanel = panel
        countdownView = hudView

        countdownKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            let consumed: Bool = MainActor.assumeIsolated {
                guard let self else { return false }
                self.cancelDelayCountdown()
                return true
            }
            return consumed ? nil : event
        }

        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickDelayCountdown()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    /// Closes all overlay & countdown panels and immediately releases ALL full-screen frozen `CGImage` memory.
    public func dismiss() {
        sessionGeneration &+= 1
        completionTask?.cancel()
        completionTask = nil
        teardownOverlayPresentationResources()
    }

    /// Dismisses any active overlay and permanently closes/releases all warm-pooled panels (e.g. on app termination).
    public func teardownAndPurgePool() {
        dismiss()
        invalidatePanelPool()
    }

    private func invalidatePanelPool() {
        if isActive {
            poolInvalidatedDuringSession = true
        }
        for (_, entry) in pooledPanelsByDisplayID {
            entry.view.releaseAllResources(preserveForPool: false)
            entry.panel.orderOut(nil)
            entry.panel.contentView = nil
            entry.panel.close()
        }
        pooledPanelsByDisplayID.removeAll()
    }

    /// Hides visible overlay panels, releases ALL full-screen frozen snapshot & pixel memory immediately,
    /// and returns clean empty panels to the warm pool for instant next-hotkey reuse (without incrementing
    /// `sessionGeneration` or cancelling an in-flight async completion task).
    private func teardownOverlayPresentationResources() {
        removeOverlayKeyMonitor()

        axQueryGeneration &+= 1
        axPrescanGeneration &+= 1
        axThrottleTask?.cancel()
        axThrottleTask = nil
        axPendingQuery = nil
        axInFlight = false
        prescannedGlobalWindowIDs.removeAll()

        cleanupCountdownHUD()

        let shouldPool = !poolInvalidatedDuringSession
        var returnedPanelIDs: Set<ObjectIdentifier> = []

        for (displayID, view) in displayViews {
            view.releaseAllResources(preserveForPool: shouldPool)
            if let panel = overlayPanels.first(where: { $0.contentView === view }) {
                returnedPanelIDs.insert(ObjectIdentifier(panel))
                panel.orderOut(nil)
                if shouldPool {
                    pooledPanelsByDisplayID[displayID] = (panel: panel, view: view)
                } else {
                    panel.contentView = nil
                    panel.close()
                }
            }
        }
        for panel in overlayPanels where !returnedPanelIDs.contains(ObjectIdentifier(panel)) {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        overlayPanels.removeAll()
        displayViews.removeAll()
        poolInvalidatedDuringSession = false

        // Immediately drop full-screen frozen snapshot references so memory returns to baseline.
        currentSnapshot = nil
        sortedWindows.removeAll()
        selectedWindowIDs.removeAll()
        activeDisplayID = nil
        onCompleteCallback = nil
        onCancelCallback = nil
        previousFrontmostApp = nil
        historyCursor = nil
        lastPointerUpUptime = nil
        preferFullWindowHover = false
        isCompleting = false
        isActive = false
    }

    private func installOverlayKeyMonitor() {
        removeOverlayKeyMonitor()
        overlayKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self] event in
            if event.type == .leftMouseUp {
                MainActor.assumeIsolated {
                    if let self, self.isActive {
                        self.lastPointerUpUptime = ProcessInfo.processInfo.systemUptime
                    }
                }
                return event
            }
            let consumed: Bool = MainActor.assumeIsolated {
                guard let self, self.isActive else { return false }
                let targetPanel = self.overlayPanels.first(where: { $0.windowNumber == event.windowNumber })
                    ?? (NSApp.keyWindow as? OverlayPanel).flatMap { kp in
                        self.overlayPanels.contains(where: { $0 === kp }) ? kp : nil
                    }
                guard let panel = targetPanel,
                      let view = panel.contentView as? OverlayDisplayView else {
                    return false
                }
                // Strict IME & inline text-editing safety: never intercept keys while NSTextView field editor is active.
                if panel.firstResponder is NSTextView {
                    return false
                }
                // Swallow synthetic keystrokes injected by external drag-selection tools (VelaTap/PopClip/Bob/Easydict)
                // before AppKit's Edit -> Copy menu or key handlers can copy and close the overlay mid-edit.
                if view.shouldSwallowSyntheticKeyEvent(event) {
                    return true
                }
                return view.handleCommandKeyEquivalent(event)
            }
            return consumed ? nil : event
        }
    }

    private func removeOverlayKeyMonitor() {
        if let monitor = overlayKeyMonitor {
            NSEvent.removeMonitor(monitor)
            overlayKeyMonitor = nil
        }
    }

    private func reactivateAppIfNeeded(_ app: NSRunningApplication?) {
        guard let app, !app.isTerminated else { return }
        app.activate()
    }

    // MARK: - Countdown Internals

    private func tickDelayCountdown() {
        countdownRemaining -= 1
        if countdownRemaining > 0 {
            countdownView?.update(secondsRemaining: countdownRemaining)
            return
        }

        let fire = countdownFireCallback
        let expectedGen = sessionGeneration
        cleanupCountdownHUD()
        isActive = false

        // Allow WindowServer one brief frame to composite away the HUD before capturing.
        countdownFireTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 70_000_000)
            guard let self, !Task.isCancelled, self.sessionGeneration == expectedGen else { return }
            self.countdownFireTask = nil
            fire?()
        }
    }

    private func cancelDelayCountdown() {
        sessionGeneration &+= 1
        let cancel = countdownCancelCallback
        cleanupCountdownHUD()
        isActive = false
        cancel?()
    }

    private func cleanupCountdownHUD() {
        countdownFireTask?.cancel()
        countdownFireTask = nil

        countdownTimer?.invalidate()
        countdownTimer = nil

        if let monitor = countdownKeyMonitor {
            NSEvent.removeMonitor(monitor)
            countdownKeyMonitor = nil
        }

        countdownPanel?.orderOut(nil)
        countdownPanel?.contentView = nil
        countdownPanel?.close()
        countdownPanel = nil
        countdownView = nil
        countdownFireCallback = nil
        countdownCancelCallback = nil
    }

    // MARK: - Overlay View Coordination & Async AX Hover

    fileprivate func panel(for displayID: UInt32) -> OverlayPanel? {
        guard let view = displayViews[displayID] else { return nil }
        return overlayPanels.first(where: { $0.contentView === view })
    }

    fileprivate var hasAnyActiveSelection: Bool {
        displayViews.values.contains(where: \.hasActiveSelection)
    }

    fileprivate func activateDisplay(_ displayID: UInt32) {
        if activeDisplayID == displayID {
            if let targetPanel = panel(for: displayID), !targetPanel.isKeyWindow {
                if !NSApp.isActive {
                    NSRunningApplication.current.activate(options: [.activateAllWindows])
                    NSApp.activate(ignoringOtherApps: true)
                }
                targetPanel.orderFrontRegardless()
                targetPanel.makeKey()
            }
            return
        }
        if let prevID = activeDisplayID, let prevView = displayViews[prevID] {
            prevView.clearHoverState()
        }
        activeDisplayID = displayID
        if !NSApp.isActive {
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApp.activate(ignoringOtherApps: true)
        }
        if let targetPanel = panel(for: displayID), let targetView = displayViews[displayID] {
            targetPanel.orderFrontRegardless()
            if !targetPanel.isKeyWindow {
                targetPanel.makeKey()
            }
            targetPanel.makeFirstResponder(targetView)
        }
    }

    fileprivate func clearSelectionsOnOtherDisplays(except displayID: UInt32) {
        for (id, view) in displayViews where id != displayID {
            view.clearSelection()
        }
    }

    fileprivate func clearHistoryCursor() {
        historyCursor = nil
    }

    fileprivate var hasAXProbeCapability: Bool {
        onDetectAXHierarchy != nil || onDetectAXElementRect != nil
    }

    fileprivate func hoverWindowEntries(for descriptor: DisplayDescriptor) -> [HoverWindowEntry] {
        var entries: [HoverWindowEntry] = []
        entries.reserveCapacity(sortedWindows.count)
        let df = descriptor.globalFrame.standardized.rawRect
        let tol = 2.0

        for win in sortedWindows {
            let raw = win.globalRect.standardized.rawRect
            let clipped = raw.intersection(df)
            guard clipped.width >= 4.0, clipped.height >= 4.0 else { continue }
            let isUnclipped = abs(raw.x - clipped.x) <= tol
                && abs(raw.y - clipped.y) <= tol
                && abs(raw.width - clipped.width) <= tol
                && abs(raw.height - clipped.height) <= tol
            let local = Rect2D(
                x: clipped.x - df.x,
                y: clipped.y - df.y,
                width: clipped.width,
                height: clipped.height
            )
            entries.append(
                HoverWindowEntry(
                    windowID: UInt32(win.windowID),
                    ownerPID: Int32(win.ownerPID),
                    ownerName: win.ownerName,
                    localRect: local,
                    windowLayer: win.windowLayer,
                    zOrder: win.zOrder,
                    isUnclippedInDisplay: isUnclipped
                )
            )
        }
        return entries
    }

    fileprivate func windowHoverTarget(
        atGlobalPoint point: Point2D,
        on descriptor: DisplayDescriptor
    ) -> (rect: Rect2D, window: WindowCandidate)? {
        guard let win = sortedWindows.first(where: { $0.globalRect.rawRect.contains(point) }) else {
            return nil
        }
        let clipped = win.globalRect.standardized.rawRect.intersection(descriptor.globalFrame.rawRect)
        guard !clipped.isEmpty else { return nil }
        let local = Rect2D(
            x: clipped.x - descriptor.globalFrame.x,
            y: clipped.y - descriptor.globalFrame.y,
            width: clipped.width,
            height: clipped.height
        )
        return (local, win)
    }

    /// Dispatches a fast coalesced (~12ms) Accessibility ancestor-hierarchy probe on `axQueryQueue`
    /// without blocking the main thread or queuing behind window BFS pre-scans.
    fileprivate func requestAsyncAXHover(
        atGlobalPoint point: Point2D,
        localPoint: Point2D,
        displayID: UInt32,
        windowID: CGWindowID,
        ownerPID: pid_t?,
        windowGlobalRect: DisplayGlobalRect?
    ) {
        guard isActive, !preferFullWindowHover, hasAXProbeCapability else { return }
        axPendingQuery = PendingAXQuery(
            globalPoint: point,
            localPoint: localPoint,
            displayID: displayID,
            windowID: windowID,
            ownerPID: ownerPID,
            windowGlobalRect: windowGlobalRect
        )

        // Drop-if-in-flight: latest cursor position stays in `axPendingQuery` and dispatches once current IPC returns.
        guard !axInFlight else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - axLastDispatchUptime
        let minInterval: TimeInterval = 0.012

        if elapsed < minInterval {
            if axThrottleTask == nil {
                let delayNs = UInt64(max(1_000_000, (minInterval - elapsed) * 1_000_000_000))
                axThrottleTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: delayNs)
                    guard let self, !Task.isCancelled else { return }
                    self.axThrottleTask = nil
                    self.dispatchPendingAXQueryIfReady()
                }
            }
            return
        }

        dispatchPendingAXQueryIfReady()
    }

    fileprivate func cancelPendingAXHover() {
        axQueryGeneration &+= 1
        axThrottleTask?.cancel()
        axThrottleTask = nil
        axPendingQuery = nil
    }

    /// Schedules a time-budgeted shallow BFS pre-scan for `window` on `axPrescanQueue` (once per window per session).
    fileprivate func requestBackgroundAXPrescan(for window: WindowCandidate, on displayID: UInt32) {
        guard isActive, !preferFullWindowHover,
              let prescan = onPrescanAXWindow,
              window.ownerPID > 0,
              prescannedGlobalWindowIDs.insert(window.windowID).inserted else {
            return
        }

        let expectedSessionGen = sessionGeneration
        let expectedPrescanGen = axPrescanGeneration
        let box = UncheckedAXPrescanBox(prescan: prescan)
        let targetPID = window.ownerPID
        let targetRect = window.globalRect
        let targetWID = window.windowID

        axPrescanQueue.async { [weak self] in
            let globalRects = box.prescan(targetPID, targetRect)
            guard !globalRects.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      self.isActive,
                      self.sessionGeneration == expectedSessionGen,
                      self.axPrescanGeneration == expectedPrescanGen,
                      !self.preferFullWindowHover else {
                    return
                }
                self.applyPrescannedAXElements(globalRects, forWindowID: targetWID, on: displayID)
            }
        }
    }

    /// Pre-scans the hovered window first, followed by up to 4 additional visible top windows on `displayID`,
    /// populating `HoverTargetIndex` in the background while the user sweeps across the frozen screen.
    private func prescanVisibleWindows(on displayID: UInt32, prioritizing prioritizedWindowID: CGWindowID?) {
        guard isActive, !preferFullWindowHover,
              let prescan = onPrescanAXWindow,
              let snapshot = currentSnapshot,
              let descriptor = snapshot.layout.display(id: displayID) else {
            return
        }

        let df = descriptor.globalFrame.rawRect
        var candidates: [WindowCandidate] = []
        candidates.reserveCapacity(5)

        if let prioID = prioritizedWindowID,
           let prioWin = sortedWindows.first(where: { $0.windowID == prioID }),
           prioWin.ownerPID > 0,
           prescannedGlobalWindowIDs.insert(prioWin.windowID).inserted {
            candidates.append(prioWin)
        }

        for win in sortedWindows {
            if candidates.count >= 5 { break }
            guard win.ownerPID > 0 else { continue }
            guard !win.globalRect.rawRect.intersection(df).isEmpty else { continue }
            guard prescannedGlobalWindowIDs.insert(win.windowID).inserted else { continue }
            candidates.append(win)
        }

        guard !candidates.isEmpty else { return }

        let expectedSessionGen = sessionGeneration
        let expectedPrescanGen = axPrescanGeneration
        let box = UncheckedAXPrescanBox(prescan: prescan)
        let targets = candidates.map { (wid: $0.windowID, pid: $0.ownerPID, rect: $0.globalRect) }

        axPrescanQueue.async { [weak self] in
            for target in targets {
                let globalRects = box.prescan(target.pid, target.rect)
                guard !globalRects.isEmpty else { continue }
                Task { @MainActor [weak self] in
                    guard let self,
                          self.isActive,
                          self.sessionGeneration == expectedSessionGen,
                          self.axPrescanGeneration == expectedPrescanGen,
                          !self.preferFullWindowHover else {
                        return
                    }
                    self.applyPrescannedAXElements(globalRects, forWindowID: target.wid, on: displayID)
                }
            }
        }
    }

    private func applyPrescannedAXElements(
        _ globalRects: [DisplayGlobalRect],
        forWindowID windowID: CGWindowID,
        on preferredDisplayID: UInt32
    ) {
        guard let snapshot = currentSnapshot else { return }
        for (dispID, view) in displayViews {
            guard let descriptor = snapshot.layout.display(id: dispID) else { continue }
            let df = descriptor.globalFrame.rawRect
            var localRects: [Rect2D] = []
            localRects.reserveCapacity(globalRects.count)
            for gr in globalRects {
                let clipped = gr.standardized.rawRect.intersection(df)
                if clipped.width >= 8 && clipped.height >= 8 {
                    localRects.append(
                        Rect2D(
                            x: clipped.x - df.x,
                            y: clipped.y - df.y,
                            width: clipped.width,
                            height: clipped.height
                        )
                    )
                }
            }
            if !localRects.isEmpty {
                view.applyPrescannedAXElements(localRects, windowID: windowID, allowImmediateRefinement: dispID == preferredDisplayID)
            }
        }
    }

    private func dispatchPendingAXQueryIfReady() {
        guard isActive,
              !axInFlight,
              !preferFullWindowHover,
              let query = axPendingQuery,
              hasAXProbeCapability else {
            return
        }

        axPendingQuery = nil
        axInFlight = true
        axLastDispatchUptime = ProcessInfo.processInfo.systemUptime

        let expectedAXGen = axQueryGeneration
        let expectedSessionGen = sessionGeneration
        let targetPID: pid_t? = query.ownerPID.flatMap { $0 > 0 ? $0 : nil }
        let hierarchyBox = onDetectAXHierarchy.map(UncheckedAXHierarchyBox.init(detect:))
        let singleBox = onDetectAXElementRect.map(UncheckedAXDetectorBox.init(detect:))

        axQueryQueue.async { [weak self] in
            let detectedRects: [DisplayGlobalRect]
            if let hierarchyBox {
                detectedRects = hierarchyBox.detect(query.globalPoint, targetPID, query.windowGlobalRect)
            } else if let singleBox, let one = singleBox.detect(query.globalPoint, targetPID) {
                detectedRects = [one]
            } else {
                detectedRects = []
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.axInFlight = false
                guard self.isActive,
                      self.sessionGeneration == expectedSessionGen,
                      self.axQueryGeneration == expectedAXGen,
                      !self.preferFullWindowHover else {
                    return
                }
                self.applyAsyncAXHierarchyResult(detectedRects, for: query)
                if self.axPendingQuery != nil {
                    self.scheduleCoalescedAXDispatch()
                }
            }
        }
    }

    private func scheduleCoalescedAXDispatch() {
        guard isActive, !axInFlight, !preferFullWindowHover, axPendingQuery != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - axLastDispatchUptime
        let minInterval: TimeInterval = 0.012
        if elapsed >= minInterval {
            dispatchPendingAXQueryIfReady()
        } else if axThrottleTask == nil {
            let delayNs = UInt64(max(1_000_000, (minInterval - elapsed) * 1_000_000_000))
            axThrottleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard let self, !Task.isCancelled else { return }
                self.axThrottleTask = nil
                self.dispatchPendingAXQueryIfReady()
            }
        }
    }

    private func applyAsyncAXHierarchyResult(_ axRects: [DisplayGlobalRect], for query: PendingAXQuery) {
        guard let snapshot = currentSnapshot,
              let descriptor = snapshot.layout.display(id: query.displayID),
              let view = displayViews[query.displayID] else {
            return
        }

        let df = descriptor.globalFrame.rawRect
        var localRects: [Rect2D] = []
        localRects.reserveCapacity(axRects.count)
        for axRect in axRects {
            let clipped = axRect.standardized.rawRect.intersection(df)
            if clipped.width >= 8 && clipped.height >= 8 &&
                (clipped.width < df.width - 4 || clipped.height < df.height - 4) {
                localRects.append(
                    Rect2D(
                        x: clipped.x - df.x,
                        y: clipped.y - df.y,
                        width: clipped.width,
                        height: clipped.height
                    )
                )
            }
        }
        view.applyAsyncAXHierarchy(localRects, windowID: query.windowID, probedLocalPoint: query.localPoint)
    }

    fileprivate func togglePreferFullWindowHover() -> Bool {
        preferFullWindowHover.toggle()
        cancelPendingAXHover()
        return preferFullWindowHover
    }

    fileprivate func windowCandidate(atGlobalPoint point: Point2D) -> WindowCandidate? {
        sortedWindows.first(where: { $0.globalRect.rawRect.contains(point) })
    }

    fileprivate func windowCandidate(id: CGWindowID) -> WindowCandidate? {
        sortedWindows.first(where: { $0.windowID == id })
    }

    fileprivate func toggleMultiWindowSelection(_ windowID: CGWindowID) {
        if let idx = selectedWindowIDs.firstIndex(of: windowID) {
            selectedWindowIDs.remove(at: idx)
        } else {
            selectedWindowIDs.append(windowID)
        }
        for view in displayViews.values {
            view.refreshOverlayDisplay()
        }
    }

    fileprivate func clearMultiWindowSelection() {
        guard !selectedWindowIDs.isEmpty else { return }
        selectedWindowIDs.removeAll()
        for view in displayViews.values {
            view.refreshOverlayDisplay()
        }
    }

    fileprivate func multiWindowUnionGlobalRect() -> DisplayGlobalRect? {
        guard !selectedWindowIDs.isEmpty else { return nil }
        var unionGlobal = Rect2D.zero
        for wid in selectedWindowIDs {
            guard let win = windowCandidate(id: wid) else { continue }
            unionGlobal = unionGlobal.union(win.globalRect.standardized.rawRect)
        }
        guard !unionGlobal.isEmpty else { return nil }
        return DisplayGlobalRect(unionGlobal)
    }

    fileprivate func multiWindowUnionLocalRect(for descriptor: DisplayDescriptor) -> Rect2D? {
        guard let unionGlobal = multiWindowUnionGlobalRect() else { return nil }
        let clipped = unionGlobal.rawRect.intersection(descriptor.globalFrame.rawRect)
        guard !clipped.isEmpty else { return nil }
        return Rect2D(
            x: clipped.x - descriptor.globalFrame.x,
            y: clipped.y - descriptor.globalFrame.y,
            width: clipped.width,
            height: clipped.height
        )
    }

    fileprivate func isUnclippedSingleWindow(
        _ win: WindowCandidate,
        selectionGlobalRect: DisplayGlobalRect,
        on descriptor: DisplayDescriptor
    ) -> Bool {
        guard currentConfig.windowCaptureStyle != .flatCrop else { return false }
        // Only regular / floating app windows (layers < 24) support desktop-independent rounded capture;
        // Menu Bar (24), Status popovers (25), and Context menus (101) stay exact on frozen display crop.
        guard win.windowLayer >= 0 && win.windowLayer < 24 else { return false }
        let winRaw = win.globalRect.standardized.rawRect
        let winClipped = winRaw.intersection(descriptor.globalFrame.rawRect)
        let tol = 2.0
        // Require the window to sit completely inside the display; clipped windows fall back to frozen crop so annotations never shift.
        let isUnclipped = abs(winRaw.x - winClipped.x) <= tol &&
            abs(winRaw.y - winClipped.y) <= tol &&
            abs(winRaw.width - winClipped.width) <= tol &&
            abs(winRaw.height - winClipped.height) <= tol
        guard isUnclipped else { return false }
        return abs(winRaw.x - selectionGlobalRect.x) <= tol &&
            abs(winRaw.y - selectionGlobalRect.y) <= tol &&
            abs(winRaw.width - selectionGlobalRect.width) <= tol &&
            abs(winRaw.height - selectionGlobalRect.height) <= tol
    }

    fileprivate func handleCancel() {
        let cancel = onCancelCallback
        let appToRestore = previousFrontmostApp
        dismiss()
        if let appToRestore, !appToRestore.isTerminated {
            appToRestore.activate()
        }
        cancel?()
    }

    fileprivate func notifyColorCopied(_ formatted: String) {
        if let onColorCopied {
            onColorCopied(formatted)
        } else {
            _ = ExportService.copyTextToClipboard(formatted)
        }
    }

    fileprivate func cycleColorFormat() -> ColorFormat {
        currentColorFormat = currentColorFormat.next
        return currentColorFormat
    }

    fileprivate func stepHistory(delta: Int) {
        guard !historyEntries.isEmpty, let snapshot = currentSnapshot else { return }

        let nextIndex: Int
        if let cur = historyCursor {
            nextIndex = max(0, min(historyEntries.count - 1, cur + delta))
        } else {
            nextIndex = delta < 0 ? (historyEntries.count - 1) : 0
        }
        historyCursor = nextIndex

        let entry = historyEntries[nextIndex]
        let targetDescriptor = snapshot.layout.display(id: entry.displayID)
            ?? snapshot.layout.primaryOverlapDisplay(for: entry.globalRect)
            ?? snapshot.displayFrames.first?.descriptor
        guard let descriptor = targetDescriptor, let view = displayViews[descriptor.id] else { return }

        clearMultiWindowSelection()
        clearSelectionsOnOtherDisplays(except: descriptor.id)
        activateDisplay(descriptor.id)

        let clipped = entry.globalRect.standardized.rawRect.intersection(descriptor.globalFrame.rawRect)
        let localRect: Rect2D
        if !clipped.isEmpty {
            localRect = Rect2D(
                x: clipped.x - descriptor.globalFrame.x,
                y: clipped.y - descriptor.globalFrame.y,
                width: clipped.width,
                height: clipped.height
            )
        } else {
            let w = min(entry.globalRect.width, descriptor.globalFrame.width)
            let h = min(entry.globalRect.height, descriptor.globalFrame.height)
            localRect = Rect2D(
                x: max(0, (descriptor.globalFrame.width - w) * 0.5),
                y: max(0, (descriptor.globalFrame.height - h) * 0.5),
                width: w,
                height: h
            )
        }

        let banner = L10n.format(
            "overlay.history.banner",
            languageOverride: currentConfig.languageOverride,
            nextIndex + 1,
            historyEntries.count
        )
        view.applyExternalSelection(
            localRect: localRect,
            annotations: entry.annotations,
            bannerText: banner,
            historyImage: entry.croppedImage,
            historyScale: entry.scale
        )
    }

    fileprivate func completeSelection(
        from view: OverlayDisplayView,
        descriptor: DisplayDescriptor,
        localRect: Rect2D,
        annotations: [AnnotationElement],
        singleWindow: WindowCandidate?,
        multiWindowIDs: [CGWindowID],
        historyImage: CGImage?,
        historyScale: Double?,
        action: OverlayCompletionAction
    ) {
        guard !isCompleting, let snapshot = currentSnapshot else { return }
        let stdLocal = localRect.standardized
        guard stdLocal.width >= 2, stdLocal.height >= 2 else { return }
        isCompleting = true

        let isMultiWindow = multiWindowIDs.count >= 2
        let unclippedMultiGlobal = isMultiWindow ? multiWindowUnionGlobalRect() : nil
        let globalRect = unclippedMultiGlobal ?? DisplayGlobalRect(
            x: descriptor.globalFrame.x + stdLocal.x,
            y: descriptor.globalFrame.y + stdLocal.y,
            width: stdLocal.width,
            height: stdLocal.height
        )
        lastSelectionRect = globalRect

        let appName = singleWindow?.ownerName
            ?? multiWindowIDs.first.flatMap { windowCandidate(id: $0)?.ownerName }
            ?? sortedWindows.first(where: { $0.globalRect.rawRect.intersection(globalRect.rawRect).width > 4 })?.ownerName

        let completeCb = onCompleteCallback
        let configSnapshot = currentConfig
        let use1x = downscaleTo1x
        let includeShadow = includeWindowShadowOverride
        let captureIndependentCb = onCaptureIndependentWindow
        let captureMultiCb = onCaptureMultiWindows
        let shouldRestorePreviousApp: Bool
        switch action {
        case .copy, .runOCR, .startScroll:
            shouldRestorePreviousApp = true
        case .save, .pin, .openEditor, .openBackdropEditor:
            shouldRestorePreviousApp = false
        }
        let appToReactivate = shouldRestorePreviousApp ? previousFrontmostApp : nil
        let reactivateBeforeDelivery = OverlayInteractionPolicy.shouldReactivatePreviousAppBeforeDelivery(
            isScrollingStart: action == .startScroll
        )

        // When confirming an unmoved history playback entry, deliver its stored cropped image directly.
        // Write to clipboard while VelaShot is still active BEFORE reactivating the previous app so target apps
        // inspecting `NSPasteboard.general.changeCount` on activation always see the new screenshot immediately.
        if let histImg = historyImage, action != .startScroll {
            let resolvedScale = max(1.0, historyScale ?? descriptor.scaleFactor)
            let logicalSize = CGSize(
                width: Double(histImg.width) / resolvedScale,
                height: Double(histImg.height) / resolvedScale
            )
            dismiss()
            finalizeAndDeliver(
                baseImage: histImg,
                logicalSize: logicalSize,
                displayID: descriptor.id,
                globalRect: globalRect,
                scale: resolvedScale,
                annotations: annotations,
                appName: appName,
                action: action,
                downscaleTo1x: use1x,
                config: configSnapshot,
                recordInHistory: false,
                onComplete: completeCb
            )
            reactivateAppIfNeeded(appToReactivate)
            return
        }

        // Crop detached fallback from frozen display frame BEFORE releasing snapshot memory.
        guard let displayImage = snapshot.image(for: descriptor.id) else {
            isCompleting = false
            handleCancel()
            return
        }

        // Fast path for starting scrolling capture: never waste CPU copying a full-selection crop or writing history.
        if action == .startScroll {
            let tinyPlaceholder = displayImage.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1))
                ?? displayImage
            dismiss()
            reactivateAppIfNeeded(appToReactivate)
            finalizeAndDeliver(
                baseImage: tinyPlaceholder,
                logicalSize: CGSize(width: stdLocal.width, height: stdLocal.height),
                displayID: descriptor.id,
                globalRect: globalRect,
                scale: descriptor.scaleFactor,
                annotations: [],
                appName: appName,
                action: .startScroll,
                downscaleTo1x: false,
                config: configSnapshot,
                recordInHistory: false,
                onComplete: completeCb
            )
            return
        }

        let displayLocalGlobal = DisplayGlobalRect(
            x: descriptor.globalFrame.x + stdLocal.x,
            y: descriptor.globalFrame.y + stdLocal.y,
            width: stdLocal.width,
            height: stdLocal.height
        )
        let pixelRect = snapshot.layout.toDisplayPixelRect(displayLocalGlobal, displayID: descriptor.id) ?? PixelRect(
            x: Int((stdLocal.x * descriptor.scaleFactor).rounded()),
            y: Int((stdLocal.y * descriptor.scaleFactor).rounded()),
            width: max(1, Int((stdLocal.width * descriptor.scaleFactor).rounded())),
            height: max(1, Int((stdLocal.height * descriptor.scaleFactor).rounded())),
            displayID: descriptor.id,
            scaleFactor: descriptor.scaleFactor
        )
        guard let croppedFallback = AnnotationCanvasRenderer.crop(image: displayImage, pixelRect: pixelRect) else {
            isCompleting = false
            handleCancel()
            return
        }

        let shouldUseMultiWindow = isMultiWindow && onCaptureMultiWindows != nil && action != .startScroll
        let shouldUseSingleWindow: Bool = {
            guard !shouldUseMultiWindow,
                  let win = singleWindow,
                  action != .startScroll,
                  onCaptureIndependentWindow != nil else {
                return false
            }
            // When the user drew annotations AND enabled outer window shadows, shadow margins would shift annotation geometry.
            if !annotations.isEmpty && includeShadow {
                return false
            }
            return isUnclippedSingleWindow(win, selectionGlobalRect: displayLocalGlobal, on: descriptor)
        }()

        let logicalSize = CGSize(width: stdLocal.width, height: stdLocal.height)

        // Close overlay visuals and release full-screen frozen frames immediately.
        // Keep a lightweight metadata-only snapshot (without full-screen display CGImages!) for ScreenCaptureKit window lookup.
        let scLookupSnapshot = CaptureSnapshot(
            layout: snapshot.layout,
            displayFrames: [],
            windows: snapshot.windows,
            capturedAt: snapshot.capturedAt,
            shareableContent: snapshot.shareableContent
        )
        // Keep VelaShot active until clipboard delivery finishes so the pasteboard write never races with app reactivation.
        if shouldUseMultiWindow, let multiCb = captureMultiCb {
            sessionGeneration &+= 1
            let expectedGen = sessionGeneration
            completionTask?.cancel()
            completionTask = nil
            teardownOverlayPresentationResources()

            let targetMultiRect = unclippedMultiGlobal ?? globalRect
            completionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let captured = await Self.captureWithTimeout(seconds: 1.2) {
                    try? await multiCb(multiWindowIDs, targetMultiRect, scLookupSnapshot)
                }
                guard !Task.isCancelled, self.sessionGeneration == expectedGen else { return }
                self.completionTask = nil
                let baseImage = captured?.0 ?? croppedFallback
                let baseScale = captured?.1 ?? descriptor.scaleFactor
                self.finalizeAndDeliver(
                    baseImage: baseImage,
                    logicalSize: CGSize(
                        width: Double(baseImage.width) / max(1.0, baseScale),
                        height: Double(baseImage.height) / max(1.0, baseScale)
                    ),
                    displayID: descriptor.id,
                    globalRect: targetMultiRect,
                    scale: baseScale,
                    annotations: annotations,
                    appName: appName,
                    action: action,
                    downscaleTo1x: use1x,
                    config: configSnapshot,
                    recordInHistory: true,
                    onComplete: completeCb
                )
                self.reactivateAppIfNeeded(appToReactivate)
            }
        } else if shouldUseSingleWindow, let win = singleWindow, let singleCb = captureIndependentCb {
            sessionGeneration &+= 1
            let expectedGen = sessionGeneration
            completionTask?.cancel()
            completionTask = nil
            teardownOverlayPresentationResources()

            completionTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let captured = await Self.captureWithTimeout(seconds: 1.2) {
                    try? await singleCb(win.windowID, includeShadow, scLookupSnapshot)
                }
                guard !Task.isCancelled, self.sessionGeneration == expectedGen else { return }
                self.completionTask = nil

                let baseImage: CGImage
                let baseScale: Double
                let resolvedLogicalSize: CGSize
                if let captured {
                    let capW = Double(captured.0.width) / max(1.0, captured.1)
                    let capH = Double(captured.0.height) / max(1.0, captured.1)
                    let sizeMatchesSelection = abs(capW - Double(logicalSize.width)) <= 2.5
                        && abs(capH - Double(logicalSize.height)) <= 2.5
                    if annotations.isEmpty || sizeMatchesSelection {
                        baseImage = captured.0
                        baseScale = captured.1
                        resolvedLogicalSize = CGSize(width: capW, height: capH)
                    } else {
                        baseImage = croppedFallback
                        baseScale = descriptor.scaleFactor
                        resolvedLogicalSize = logicalSize
                    }
                } else {
                    baseImage = croppedFallback
                    baseScale = descriptor.scaleFactor
                    resolvedLogicalSize = logicalSize
                }

                self.finalizeAndDeliver(
                    baseImage: baseImage,
                    logicalSize: resolvedLogicalSize,
                    displayID: descriptor.id,
                    globalRect: globalRect,
                    scale: baseScale,
                    annotations: annotations,
                    appName: appName,
                    action: action,
                    downscaleTo1x: use1x,
                    config: configSnapshot,
                    recordInHistory: true,
                    onComplete: completeCb
                )
                self.reactivateAppIfNeeded(appToReactivate)
            }
        } else {
            dismiss()
            if reactivateBeforeDelivery {
                reactivateAppIfNeeded(appToReactivate)
            }
            finalizeAndDeliver(
                baseImage: croppedFallback,
                logicalSize: logicalSize,
                displayID: descriptor.id,
                globalRect: globalRect,
                scale: descriptor.scaleFactor,
                annotations: annotations,
                appName: appName,
                action: action,
                downscaleTo1x: use1x,
                config: configSnapshot,
                recordInHistory: true,
                onComplete: completeCb
            )
            if !reactivateBeforeDelivery {
                reactivateAppIfNeeded(appToReactivate)
            }
        }
    }

    private struct UncheckedCapturedPairBox: @unchecked Sendable {
        let value: (CGImage, Double)?
    }

    /// Awaits an async single/multi-window ScreenCaptureKit call with a strict timeout so a slow capture
    /// never delays or blocks clipboard delivery (falling back cleanly to the frozen display crop).
    private static func captureWithTimeout(
        seconds: Double,
        operation: @escaping @MainActor () async -> (CGImage, Double)?
    ) async -> (CGImage, Double)? {
        let timeoutNs = UInt64(max(0.1, seconds) * 1_000_000_000)
        let boxed = await withTaskGroup(of: UncheckedCapturedPairBox?.self) { group in
            group.addTask { @MainActor in
                UncheckedCapturedPairBox(value: await operation())
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNs)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return boxed?.value
    }

    private func finalizeAndDeliver(
        baseImage: CGImage,
        logicalSize: CGSize,
        displayID: UInt32,
        globalRect: DisplayGlobalRect,
        scale: Double,
        annotations: [AnnotationElement],
        appName: String?,
        action: OverlayCompletionAction,
        downscaleTo1x: Bool,
        config: ShotConfig,
        recordInHistory: Bool,
        onComplete: (@MainActor (OverlayCaptureResult) -> Void)?
    ) {
        if recordInHistory {
            // Record ONLY the detached cropped base image + geometry + annotations in bounded LRU cache.
            appendHistoryEntry(
                globalRect: globalRect,
                displayID: displayID,
                scale: scale,
                croppedImage: baseImage,
                annotations: annotations,
                config: config
            )
        }

        let deliveredImage: CGImage
        let deliveredScale: Double
        switch action {
        case .copy, .save:
            let shouldRender = !annotations.isEmpty || (downscaleTo1x && scale > 1.0)
            if shouldRender,
               let rendered = AnnotationCanvasRenderer.render(
                   baseImage: baseImage,
                   logicalSize: logicalSize,
                   captureScale: scale,
                   elements: annotations,
                   backdrop: nil,
                   downscaleTo1x: downscaleTo1x
               ) {
                deliveredImage = rendered
            } else {
                deliveredImage = baseImage
            }
            deliveredScale = (downscaleTo1x && scale > 1.0) ? 1.0 : scale

        case .runOCR:
            // Preserve full Retina crispness for Vision OCR while honoring any redaction annotations.
            if !annotations.isEmpty,
               let rendered = AnnotationCanvasRenderer.render(
                   baseImage: baseImage,
                   logicalSize: logicalSize,
                   captureScale: scale,
                   elements: annotations,
                   backdrop: nil,
                   downscaleTo1x: false
               ) {
                deliveredImage = rendered
            } else {
                deliveredImage = baseImage
            }
            deliveredScale = scale

        case .openEditor, .openBackdropEditor, .pin, .startScroll:
            // Keep baseImage un-baked so Editor & Pin (Refresh Pin / Annotate In-Place) preserve non-destructive vector edits.
            deliveredImage = baseImage
            deliveredScale = scale
        }

        let result = OverlayCaptureResult(
            image: deliveredImage,
            sourceDisplayID: displayID,
            sourceGlobalRect: globalRect,
            captureScale: deliveredScale,
            annotations: annotations,
            sourceAppName: appName,
            action: action,
            downscaleTo1x: downscaleTo1x
        )
        onComplete?(result)
    }

    private func appendHistoryEntry(
        globalRect: DisplayGlobalRect,
        displayID: UInt32,
        scale: Double,
        croppedImage: CGImage,
        annotations: [AnnotationElement],
        config: ShotConfig
    ) {
        let estimated = max(1, croppedImage.bytesPerRow * croppedImage.height)
        let budget = max(16 * 1024 * 1024, config.historyMemoryBudgetBytes)
        let limit = max(1, config.historyLimit)

        // Never allow a single oversized image to breach the configured memory budget.
        guard estimated <= budget else { return }

        let entry = CaptureHistoryEntry(
            globalRect: globalRect,
            displayID: displayID,
            scale: scale,
            croppedImage: croppedImage,
            annotations: annotations,
            estimatedBytes: estimated,
            capturedAt: Date()
        )
        historyEntries.append(entry)
        historyTotalBytes += estimated

        while historyEntries.count > limit || (historyTotalBytes > budget && historyEntries.count > 1) {
            let removed = historyEntries.removeFirst()
            historyTotalBytes = max(0, historyTotalBytes - removed.estimatedBytes)
        }
    }
}

// MARK: - Keyable Borderless Overlay Panel

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !(firstResponder is NSTextView),
           let overlayView = contentView as? OverlayDisplayView {
            if overlayView.shouldSwallowSyntheticKeyEvent(event) {
                return true
            }
            if overlayView.handleCommandKeyEquivalent(event) {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Delay Countdown HUD View (iOS 27 Liquid Glass)

@MainActor
private final class DelayCountdownHUDView: NSView {
    var onEscapePressed: (() -> Void)?

    private let languageOverride: String?
    private let glassView = NSVisualEffectView()
    private let numberLabel = NSTextField(labelWithString: "3")
    private let titleLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame frameRect: NSRect, languageOverride: String?) {
        self.languageOverride = languageOverride
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.masksToBounds = false

        glassView.frame = bounds
        glassView.autoresizingMask = [.width, .height]
        glassView.material = .hudWindow
        glassView.blendingMode = .withinWindow
        glassView.state = .active
        glassView.wantsLayer = true
        glassView.layer?.cornerRadius = 18
        glassView.layer?.masksToBounds = true
        glassView.layer?.borderWidth = 1.0
        glassView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor

        let frostTint = NSView(frame: bounds)
        frostTint.autoresizingMask = [.width, .height]
        frostTint.wantsLayer = true
        frostTint.layer?.backgroundColor = NSColor(srgbRed: 22.0 / 255.0, green: 24.0 / 255.0, blue: 30.0 / 255.0, alpha: 0.42).cgColor
        glassView.addSubview(frostTint)
        addSubview(glassView)

        numberLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 46, weight: .bold)
        numberLabel.textColor = NSColor(srgbRed: 0x5A / 255.0, green: 0xC8 / 255.0, blue: 0xFA / 255.0, alpha: 1.0)
        numberLabel.alignment = .center

        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.alignment = .center

        hintLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.72)
        hintLabel.alignment = .center
        hintLabel.stringValue = L10n.tr("overlay.delay.cancel", languageOverride: languageOverride)

        let cancelTitle = L10n.tr("common.cancel", languageOverride: languageOverride)
        let cancelBtn = OverlayToolbarButton(style: .pill, horizontalPadding: 14)
        cancelBtn.target = self
        cancelBtn.action = #selector(handleCancelClick)
        cancelBtn.toolTip = "\(cancelTitle) (Esc)"
        cancelBtn.setAccessibilityLabel(cancelTitle)
        cancelBtn.layer?.cornerRadius = 12
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        cancelBtn.attributedTitle = NSAttributedString(
            string: cancelTitle,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: NSColor.white,
                .paragraphStyle: para
            ]
        )
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            cancelBtn.heightAnchor.constraint(equalToConstant: 24),
            cancelBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 80)
        ])

        let stack = NSStackView(views: [numberLabel, titleLabel, hintLabel, cancelBtn])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 5
        stack.setCustomSpacing(9, after: hintLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        glassView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: glassView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: glassView.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: glassView.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: glassView.trailingAnchor, constant: -12)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(secondsRemaining: Int) {
        numberLabel.stringValue = "\(secondsRemaining)"
        titleLabel.stringValue = L10n.format(
            "overlay.delay.countdown",
            languageOverride: languageOverride,
            secondsRemaining
        )
    }

    @objc private func handleCancelClick() {
        onEscapePressed?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscapePressed?()
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - GPU-Composited Overlay Backdrop, Hover Chrome, Badge & Loupe Views

/// Weak-reference trampoline for `CADisplayLink` so `OverlayDisplayView` can never retain-cycle.
@MainActor
private final class OverlayDisplayLinkProxy: NSObject {
    weak var owner: OverlayDisplayView?

    init(owner: OverlayDisplayView) {
        self.owner = owner
    }

    @objc func onDisplayLinkTick(_ link: CADisplayLink) {
        owner?.handleHoverDisplayLinkTick(link)
    }
}

/// Static GPU-composited backdrop layer host: displays the frozen full-screen `CGImage`
/// (`backgroundLayer`), the `evenOdd` dimmed surround (`dimMaskLayer`), and any cached
/// privacy/history selection image (`selectionEffectLayer`) with ZERO CPU full-screen blitting.
@MainActor
private final class OverlayBackdropHostView: NSView {
    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "contents": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "path": NSNull(),
        "fillColor": NSNull()
    ]

    private let backgroundLayer = CALayer()
    private let dimMaskLayer = CAShapeLayer()
    private let selectionEffectLayer = CALayer()

    private var lastDimBounds: CGRect = .zero
    private var lastDimCutout: Rect2D?
    private var lastDimCornerRadius: CGFloat = -1
    private var lastDimAlpha: CGFloat = -1
    private var lastEffectRect: CGRect = .zero
    private var lastEffectImageID: ObjectIdentifier?
    private var lastEffectHidden: Bool = true

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(frame: NSRect, displayImage: CGImage) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true

        backgroundLayer.frame = bounds
        backgroundLayer.contentsGravity = .resize
        backgroundLayer.isOpaque = true
        backgroundLayer.actions = Self.disabledActions
        backgroundLayer.contents = displayImage

        dimMaskLayer.frame = bounds
        dimMaskLayer.fillRule = .evenOdd
        dimMaskLayer.actions = Self.disabledActions

        selectionEffectLayer.contentsGravity = .resize
        selectionEffectLayer.isHidden = true
        selectionEffectLayer.actions = Self.disabledActions

        layer?.addSublayer(backgroundLayer)
        layer?.addSublayer(dimMaskLayer)
        layer?.addSublayer(selectionEffectLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateDimMask(
        cutout: Rect2D?,
        cornerRadius: CGFloat = 0,
        alpha: CGFloat,
        colorSpace: CGColorSpace
    ) {
        let currentBounds = bounds
        let safeRadius = max(0, cornerRadius)
        guard currentBounds != lastDimBounds
            || cutout != lastDimCutout
            || abs(safeRadius - lastDimCornerRadius) > 0.05
            || abs(alpha - lastDimAlpha) > 1e-4 else {
            return
        }
        lastDimBounds = currentBounds
        lastDimCutout = cutout
        lastDimCornerRadius = safeRadius
        lastDimAlpha = alpha

        let path = CGMutablePath()
        path.addRect(currentBounds)
        if let cutout = cutout?.standardized, !cutout.isEmpty {
            let cgR = CGRect(x: cutout.x, y: cutout.y, width: cutout.width, height: cutout.height)
            let clampedR = min(safeRadius, min(cgR.width, cgR.height) * 0.5)
            if clampedR > 0.25 {
                path.addRoundedRect(in: cgR, cornerWidth: clampedR, cornerHeight: clampedR)
            } else {
                path.addRect(cgR)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimMaskLayer.frame = currentBounds
        dimMaskLayer.path = path
        dimMaskLayer.fillColor = CGColor(colorSpace: colorSpace, components: [0, 0, 0, alpha])
            ?? CGColor(red: 0, green: 0, blue: 0, alpha: alpha)
        CATransaction.commit()
    }

    func updateSelectionEffect(image: CGImage?, frame: CGRect, hidden: Bool) {
        let imgID = image.map(ObjectIdentifier.init)
        guard hidden != lastEffectHidden || (!hidden && (imgID != lastEffectImageID || frame != lastEffectRect)) else {
            return
        }
        lastEffectHidden = hidden
        lastEffectImageID = imgID
        lastEffectRect = frame

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionEffectLayer.isHidden = hidden || image == nil
        if !hidden, let image {
            selectionEffectLayer.frame = frame
            selectionEffectLayer.contents = image
        } else {
            selectionEffectLayer.contents = nil
        }
        CATransaction.commit()
    }

    func reconfigure(frame: NSRect, displayImage: CGImage) {
        if self.frame != frame {
            self.frame = frame
        }
        lastDimBounds = .zero
        lastDimCutout = nil
        lastDimCornerRadius = -1
        lastDimAlpha = -1
        lastEffectRect = .zero
        lastEffectImageID = nil
        lastEffectHidden = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundLayer.frame = bounds
        backgroundLayer.contents = displayImage
        dimMaskLayer.frame = bounds
        dimMaskLayer.path = nil
        selectionEffectLayer.isHidden = true
        selectionEffectLayer.contents = nil
        CATransaction.commit()
    }

    func releaseResources() {
        lastDimBounds = .zero
        lastDimCutout = nil
        lastDimCornerRadius = -1
        lastDimAlpha = -1
        lastEffectRect = .zero
        lastEffectImageID = nil
        lastEffectHidden = true

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundLayer.contents = nil
        selectionEffectLayer.contents = nil
        selectionEffectLayer.isHidden = true
        dimMaskLayer.path = nil
        CATransaction.commit()
    }
}

/// Pure GPU `CAShapeLayer` + `CALayer` hover highlight & precision alignment crosshair surface.
/// Runs at locked 120Hz via `CADisplayLink` with ZERO full-screen CPU bitmap redraws:
/// - Inner-aligned luminous Liquid Blue/Cyan border (never clipped at screen edges)
/// - Crisp outer dark contrast hairline + white specular inner rim + sculpted corner L-brackets
/// - Subtle translucent inner glass tint when locking onto small UI sub-elements
/// - Ultra-crisp 1-pixel alignment crosshairs with center cursor clearance
@MainActor
private final class OverlayHoverChromeView: NSView {
    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "path": NSNull(),
        "strokeColor": NSNull(),
        "fillColor": NSNull(),
        "lineWidth": NSNull(),
        "backgroundColor": NSNull()
    ]

    private static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let outerDarkContrastCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [0.0, 0.0, 0.0, 0.42])
        ?? CGColor(red: 0, green: 0, blue: 0, alpha: 0.42)
    private static let luminousGlowCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 148.0 / 255.0, 1.0, 0.34])
        ?? CGColor(red: 10.0 / 255.0, green: 148.0 / 255.0, blue: 1.0, alpha: 0.34)
    private static let mainBorderCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [24.0 / 255.0, 152.0 / 255.0, 1.0, 0.98])
        ?? CGColor(red: 24.0 / 255.0, green: 152.0 / 255.0, blue: 1.0, alpha: 0.98)
    private static let innerSpecularCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1.0, 1.0, 1.0, 0.56])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.56)
    private static let cornerBracketCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [232.0 / 255.0, 248.0 / 255.0, 1.0, 0.96])
        ?? CGColor(red: 0.91, green: 0.97, blue: 1.0, alpha: 0.96)
    private static let subElementTintCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, 0.055])
        ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 0.055)
    private static let crosshairLineCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [90.0 / 255.0, 200.0 / 255.0, 250.0 / 255.0, 0.36])
        ?? CGColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 0.36)

    private let crosshairHLeft = CALayer()
    private let crosshairHRight = CALayer()
    private let crosshairVTop = CALayer()
    private let crosshairVBottom = CALayer()

    private let tintFillLayer = CAShapeLayer()
    private let outerContrastLayer = CAShapeLayer()
    private let glowBorderLayer = CAShapeLayer()
    private let mainBorderLayer = CAShapeLayer()
    private let innerSpecLayer = CAShapeLayer()
    private let cornerBracketsLayer = CAShapeLayer()

    private var backingScale: CGFloat
    private var lastHighlightRect: Rect2D?
    private var lastCornerRadius: CGFloat = -1
    private var lastIsSubElement: Bool = false
    private var lastCrosshairPoint: Point2D?
    private var lastCrosshairVisible: Bool = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(frame: NSRect, backingScale: Double) {
        self.backingScale = CGFloat(max(1.0, backingScale))
        super.init(frame: frame)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true

        for guide in [crosshairHLeft, crosshairHRight, crosshairVTop, crosshairVBottom] {
            guide.backgroundColor = Self.crosshairLineCG
            guide.isHidden = true
            guide.actions = Self.disabledActions
            layer?.addSublayer(guide)
        }

        tintFillLayer.fillColor = Self.subElementTintCG
        tintFillLayer.strokeColor = nil
        tintFillLayer.isHidden = true
        tintFillLayer.actions = Self.disabledActions

        glowBorderLayer.fillColor = nil
        glowBorderLayer.strokeColor = Self.luminousGlowCG
        glowBorderLayer.lineWidth = 5.0
        glowBorderLayer.lineJoin = .round
        glowBorderLayer.isHidden = true
        glowBorderLayer.actions = Self.disabledActions

        outerContrastLayer.fillColor = nil
        outerContrastLayer.strokeColor = Self.outerDarkContrastCG
        outerContrastLayer.lineWidth = 3.2
        outerContrastLayer.lineJoin = .round
        outerContrastLayer.isHidden = true
        outerContrastLayer.actions = Self.disabledActions

        mainBorderLayer.fillColor = nil
        mainBorderLayer.strokeColor = Self.mainBorderCG
        mainBorderLayer.lineWidth = 2.0
        mainBorderLayer.lineJoin = .round
        mainBorderLayer.isHidden = true
        mainBorderLayer.actions = Self.disabledActions

        innerSpecLayer.fillColor = nil
        innerSpecLayer.strokeColor = Self.innerSpecularCG
        innerSpecLayer.lineWidth = 0.75
        innerSpecLayer.lineJoin = .round
        innerSpecLayer.isHidden = true
        innerSpecLayer.actions = Self.disabledActions

        cornerBracketsLayer.fillColor = nil
        cornerBracketsLayer.strokeColor = Self.cornerBracketCG
        cornerBracketsLayer.lineWidth = 2.4
        cornerBracketsLayer.lineCap = .round
        cornerBracketsLayer.lineJoin = .round
        cornerBracketsLayer.isHidden = true
        cornerBracketsLayer.actions = Self.disabledActions

        layer?.addSublayer(tintFillLayer)
        layer?.addSublayer(glowBorderLayer)
        layer?.addSublayer(outerContrastLayer)
        layer?.addSublayer(mainBorderLayer)
        layer?.addSublayer(innerSpecLayer)
        layer?.addSublayer(cornerBracketsLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateHighlight(rect: Rect2D?, cornerRadius: CGFloat, isSubElement: Bool) {
        let clampedR = max(0, cornerRadius)
        guard rect != lastHighlightRect
            || abs(clampedR - lastCornerRadius) > 0.05
            || isSubElement != lastIsSubElement else {
            return
        }
        lastHighlightRect = rect
        lastCornerRadius = clampedR
        lastIsSubElement = isSubElement

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let r = rect?.standardized, r.width >= 2, r.height >= 2 else {
            tintFillLayer.isHidden = true
            outerContrastLayer.isHidden = true
            glowBorderLayer.isHidden = true
            mainBorderLayer.isHidden = true
            innerSpecLayer.isHidden = true
            cornerBracketsLayer.isHidden = true
            return
        }

        let rawCG = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
        // Inner-align the main border by 1pt so full-screen / screen-edge windows never clip half their stroke.
        let mainInset: CGFloat = min(1.0, min(rawCG.width, rawCG.height) * 0.25)
        let mainRect = rawCG.insetBy(dx: mainInset, dy: mainInset)
        let mainRadius = max(0, min(clampedR, min(mainRect.width, mainRect.height) * 0.5))
        let mainPath = Self.makeRectPath(mainRect, radius: mainRadius)

        let rawRadius = max(0, min(clampedR, min(rawCG.width, rawCG.height) * 0.5))
        let fillPath = Self.makeRectPath(rawCG, radius: rawRadius)

        tintFillLayer.path = fillPath
        tintFillLayer.isHidden = !isSubElement

        outerContrastLayer.path = mainPath
        outerContrastLayer.isHidden = false

        glowBorderLayer.path = mainPath
        glowBorderLayer.isHidden = false

        mainBorderLayer.path = mainPath
        mainBorderLayer.isHidden = false

        if mainRect.width >= 10 && mainRect.height >= 10 {
            let specRect = mainRect.insetBy(dx: 1.25, dy: 1.25)
            let specRadius = max(0, min(max(0, mainRadius - 1.25), min(specRect.width, specRect.height) * 0.5))
            innerSpecLayer.path = Self.makeRectPath(specRect, radius: specRadius)
            innerSpecLayer.isHidden = false
        } else {
            innerSpecLayer.isHidden = true
        }

        if mainRect.width >= 28 && mainRect.height >= 28 {
            let arm = min(13.0, min(mainRect.width, mainRect.height) * 0.22)
            let bRect = mainRect.insetBy(dx: 0.25, dy: 0.25)
            let cornerR = min(mainRadius, arm * 0.65)
            cornerBracketsLayer.path = Self.makeCornerBracketsPath(in: bRect, armLength: arm, radius: cornerR)
            cornerBracketsLayer.isHidden = false
        } else {
            cornerBracketsLayer.isHidden = true
        }
    }

    func updateCrosshairs(at point: Point2D?, visible: Bool) {
        let shouldShow = visible && point != nil
        guard shouldShow != lastCrosshairVisible || (shouldShow && point != lastCrosshairPoint) else {
            return
        }
        lastCrosshairVisible = shouldShow
        lastCrosshairPoint = point

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard shouldShow, let pt = point else {
            crosshairHLeft.isHidden = true
            crosshairHRight.isHidden = true
            crosshairVTop.isHidden = true
            crosshairVBottom.isHidden = true
            return
        }

        let thickness: CGFloat = max(0.75, 1.0 / backingScale)
        let gap: CGFloat = 9.0
        let cx = (CGFloat(pt.x) * backingScale).rounded() / backingScale
        let cy = (CGFloat(pt.y) * backingScale).rounded() / backingScale
        let w = bounds.width
        let h = bounds.height

        let leftW = max(0, cx - gap)
        let rightX = min(w, cx + gap)
        let rightW = max(0, w - rightX)
        let topH = max(0, cy - gap)
        let bottomY = min(h, cy + gap)
        let bottomH = max(0, h - bottomY)

        crosshairHLeft.frame = CGRect(x: 0, y: cy - thickness * 0.5, width: leftW, height: thickness)
        crosshairHLeft.isHidden = leftW <= 0

        crosshairHRight.frame = CGRect(x: rightX, y: cy - thickness * 0.5, width: rightW, height: thickness)
        crosshairHRight.isHidden = rightW <= 0

        crosshairVTop.frame = CGRect(x: cx - thickness * 0.5, y: 0, width: thickness, height: topH)
        crosshairVTop.isHidden = topH <= 0

        crosshairVBottom.frame = CGRect(x: cx - thickness * 0.5, y: bottomY, width: thickness, height: bottomH)
        crosshairVBottom.isHidden = bottomH <= 0
    }

    func reconfigure(frame: NSRect, backingScale: Double) {
        self.backingScale = CGFloat(max(1.0, backingScale))
        if self.frame != frame {
            self.frame = frame
        }
        releaseResources()
    }

    func releaseResources() {
        lastHighlightRect = nil
        lastCornerRadius = -1
        lastIsSubElement = false
        lastCrosshairPoint = nil
        lastCrosshairVisible = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintFillLayer.path = nil
        tintFillLayer.isHidden = true
        outerContrastLayer.path = nil
        outerContrastLayer.isHidden = true
        glowBorderLayer.path = nil
        glowBorderLayer.isHidden = true
        mainBorderLayer.path = nil
        mainBorderLayer.isHidden = true
        innerSpecLayer.path = nil
        innerSpecLayer.isHidden = true
        cornerBracketsLayer.path = nil
        cornerBracketsLayer.isHidden = true
        crosshairHLeft.isHidden = true
        crosshairHRight.isHidden = true
        crosshairVTop.isHidden = true
        crosshairVBottom.isHidden = true
        CATransaction.commit()
    }

    private static func makeRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        if radius > 0.25 {
            return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        return CGPath(rect: rect, transform: nil)
    }

    private static func makeCornerBracketsPath(in rect: CGRect, armLength: CGFloat, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let x1 = rect.minX
        let y1 = rect.minY
        let x2 = rect.maxX
        let y2 = rect.maxY
        let r = max(0, min(radius, armLength * 0.65))

        // Top-left
        path.move(to: CGPoint(x: x1, y: y1 + armLength))
        if r > 0.25 {
            path.addLine(to: CGPoint(x: x1, y: y1 + r))
            path.addQuadCurve(to: CGPoint(x: x1 + r, y: y1), control: CGPoint(x: x1, y: y1))
        } else {
            path.addLine(to: CGPoint(x: x1, y: y1))
        }
        path.addLine(to: CGPoint(x: x1 + armLength, y: y1))

        // Top-right
        path.move(to: CGPoint(x: x2 - armLength, y: y1))
        if r > 0.25 {
            path.addLine(to: CGPoint(x: x2 - r, y: y1))
            path.addQuadCurve(to: CGPoint(x: x2, y: y1 + r), control: CGPoint(x: x2, y: y1))
        } else {
            path.addLine(to: CGPoint(x: x2, y: y1))
        }
        path.addLine(to: CGPoint(x: x2, y: y1 + armLength))

        // Bottom-right
        path.move(to: CGPoint(x: x2, y: y2 - armLength))
        if r > 0.25 {
            path.addLine(to: CGPoint(x: x2, y: y2 - r))
            path.addQuadCurve(to: CGPoint(x: x2 - r, y: y2), control: CGPoint(x: x2, y: y2))
        } else {
            path.addLine(to: CGPoint(x: x2, y: y2))
        }
        path.addLine(to: CGPoint(x: x2 - armLength, y: y2))

        // Bottom-left
        path.move(to: CGPoint(x: x1 + armLength, y: y2))
        if r > 0.25 {
            path.addLine(to: CGPoint(x: x1 + r, y: y2))
            path.addQuadCurve(to: CGPoint(x: x1, y: y2 - r), control: CGPoint(x: x1, y: y2))
        } else {
            path.addLine(to: CGPoint(x: x1, y: y2))
        }
        path.addLine(to: CGPoint(x: x1, y: y2 - armLength))

        return path
    }
}

/// Compact GPU-layered frosted glass dimension & target-layer capsule.
/// Glides alongside the hover/selection frame via `frame.origin` without dirtying the full-screen canvas!
@MainActor
private final class OverlayDimensionBadgeView: NSView {
    private static let badgeHeight: CGFloat = 24
    private static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let bgFillCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [18.0 / 255.0, 20.0 / 255.0, 26.0 / 255.0, 0.88])
        ?? CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 0.88)
    private static let rimStrokeCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1.0, 1.0, 1.0, 0.22])
        ?? CGColor(red: 1, green: 1, blue: 1, alpha: 0.22)

    private static let truncPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()
    private static let primaryAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
        .foregroundColor: NSColor.white,
        .paragraphStyle: truncPara
    ]
    private static let secondaryPxAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.56),
        .paragraphStyle: truncPara
    ]
    private static let dotAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11.0, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.38),
        .paragraphStyle: truncPara
    ]
    private static let ownerAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11.0, weight: .medium),
        .foregroundColor: NSColor.white.withAlphaComponent(0.84),
        .paragraphStyle: truncPara
    ]
    private static let accentTagAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0x64 / 255.0, green: 0xD2 / 255.0, blue: 1.0, alpha: 0.98),
        .paragraphStyle: truncPara
    ]

    private var cachedKey: String = ""
    private var attributedContent = NSAttributedString()
    private var contentTextSize: NSSize = .zero

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 120, height: Self.badgeHeight))
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerRadius = 8
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.34
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        for rect: Rect2D?,
        in containerBounds: NSRect,
        scaleFactor: Double,
        ownerLabel: String?,
        windowModeTag: String?,
        downscale1x: Bool,
        layerBadge: String?
    ) {
        guard let r = rect?.standardized, r.width >= 2, r.height >= 2 else {
            if !isHidden {
                isHidden = true
            }
            return
        }

        let ptW = Int(r.width.rounded())
        let ptH = Int(r.height.rounded())
        let pxW = Int((r.width * scaleFactor).rounded())
        let pxH = Int((r.height * scaleFactor).rounded())
        let isRetina = abs(scaleFactor - 1.0) >= 0.05

        let key = "\(ptW)x\(ptH)|\(pxW)x\(pxH)|\(isRetina)|\(ownerLabel ?? "")|\(windowModeTag ?? "")|\(downscale1x)|\(layerBadge ?? "")"
        let maxW = min(360.0, max(110.0, containerBounds.width - 12.0))

        if key != cachedKey {
            cachedKey = key
            let attr = NSMutableAttributedString()
            if isRetina {
                attr.append(NSAttributedString(string: "\(ptW) × \(ptH)", attributes: Self.primaryAttrs))
                attr.append(NSAttributedString(string: "  \(pxW)×\(pxH)px", attributes: Self.secondaryPxAttrs))
            } else {
                attr.append(NSAttributedString(string: "\(pxW) × \(pxH) px", attributes: Self.primaryAttrs))
            }

            if let owner = ownerLabel, !owner.isEmpty {
                attr.append(NSAttributedString(string: " · ", attributes: Self.dotAttrs))
                attr.append(NSAttributedString(string: owner, attributes: Self.ownerAttrs))
            }

            if let modeTag = windowModeTag, !modeTag.isEmpty {
                attr.append(NSAttributedString(string: " · ", attributes: Self.dotAttrs))
                attr.append(NSAttributedString(string: modeTag, attributes: Self.accentTagAttrs))
            }

            if let layerBadge, !layerBadge.isEmpty {
                attr.append(NSAttributedString(string: "  \(layerBadge)", attributes: Self.accentTagAttrs))
            }

            if downscale1x && isRetina {
                attr.append(NSAttributedString(string: "  1x", attributes: Self.accentTagAttrs))
            }

            attributedContent = attr
            contentTextSize = attr.size()
            let nextW = min(maxW, ceil(contentTextSize.width) + 18.0)
            if abs(frame.width - nextW) > 0.5 || abs(frame.height - Self.badgeHeight) > 0.5 {
                frame.size = NSSize(width: nextW, height: Self.badgeHeight)
                layer?.shadowPath = CGPath(
                    roundedRect: CGRect(origin: .zero, size: frame.size),
                    cornerWidth: 8,
                    cornerHeight: 8,
                    transform: nil
                )
            }
            needsDisplay = true
        }

        let badgeW = frame.width
        let badgeH = Self.badgeHeight
        var bx = CGFloat(r.minX)
        var by = CGFloat(r.minY) - badgeH - 7.0
        if by < 6.0 {
            by = CGFloat(r.minY) + 8.0
            if bx < 8.0 {
                bx = CGFloat(r.minX) + 8.0
            }
        }
        bx = max(6.0, min(containerBounds.width - badgeW - 6.0, bx)).rounded()
        by = max(6.0, min(containerBounds.height - badgeH - 6.0, by)).rounded()

        if abs(frame.origin.x - bx) > 0.25 || abs(frame.origin.y - by) > 0.25 {
            setFrameOrigin(NSPoint(x: bx, y: by))
        }
        if isHidden {
            isHidden = false
        }
    }

    func reset() {
        cachedKey = ""
        attributedContent = NSAttributedString()
        contentTextSize = .zero
        isHidden = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let pillRect = bounds
        let path = CGPath(roundedRect: pillRect, cornerWidth: 8, cornerHeight: 8, transform: nil)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(Self.bgFillCG)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(Self.rimStrokeCG)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let textH = ceil(contentTextSize.height)
        let textRect = NSRect(
            x: 9.0,
            y: (pillRect.height - textH) * 0.5,
            width: max(16.0, pillRect.width - 18.0),
            height: textH
        )
        attributedContent.draw(in: textRect)
    }
}

/// Transparent vector-only drawing surface layered above `OverlayHoverChromeView`.
/// Receives targeted dirty-rect invalidations for active selections, vector annotations, and Pixel Ruler.
@MainActor
private final class OverlayChromeCanvasView: NSView {
    var onDraw: ((CGContext, NSRect) -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        onDraw?(ctx, dirtyRect)
    }
}

// MARK: - Per-Display Interactive Overlay View

@MainActor
private final class OverlayDisplayView: NSView, NSTextFieldDelegate {
    private static let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let nativeBGRABitmapInfo: UInt32 =
        CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    private enum SelectionDragMode {
        case none
        case creating(anchor: Point2D, didDragBeyondThreshold: Bool)
        case movingSelection(startMouse: Point2D, originalRect: Rect2D)
        case resizingSelection(handle: SelectionHandle, originalRect: Rect2D)
        case drawingAnnotation(anchor: Point2D)
        case movingAnnotation(id: UUID, startMouse: Point2D, snapshot: AnnotationElement)
        case resizingAnnotation(id: UUID, handle: ResizeHandle, snapshot: AnnotationElement)
    }

    private enum SelectionHandle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private struct DirectPixelView {
        enum ChannelOrder {
            case bgra
            case rgba
            case argb
            case abgr
        }

        let cfData: CFData
        let baseAddress: UnsafePointer<UInt8>
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let isBGRA: Bool
        let channelOrder: ChannelOrder
        let isSRGBDirectSafe: Bool
        let isValid4Channel8Bit: Bool

        init?(image: CGImage) {
            guard image.width > 0,
                  image.height > 0,
                  image.bitsPerComponent == 8,
                  image.bitsPerPixel == 32,
                  image.bytesPerRow >= image.width * 4,
                  let provider = image.dataProvider,
                  let data = provider.data,
                  let ptr = CFDataGetBytePtr(data) else {
                return nil
            }
            let requiredBytes = (image.height - 1) * image.bytesPerRow + image.width * 4
            guard CFDataGetLength(data) >= requiredBytes else {
                return nil
            }

            // Exclude `.noneSkipFirst` / `.noneSkipLast` where the unused padding byte is unspecified
            // and could trigger spurious edge differences in 4-channel ruler distance scans.
            let alpha = image.alphaInfo
            let byteOrder = image.bitmapInfo.intersection(.byteOrderMask)
            let order: ChannelOrder
            if byteOrder == .byteOrder32Little {
                switch alpha {
                case .premultipliedFirst, .first:
                    order = .bgra
                case .premultipliedLast, .last:
                    order = .abgr
                default:
                    return nil
                }
            } else {
                switch alpha {
                case .premultipliedLast, .last:
                    order = .rgba
                case .premultipliedFirst, .first:
                    order = .argb
                default:
                    return nil
                }
            }

            self.cfData = data
            self.baseAddress = ptr
            self.width = image.width
            self.height = image.height
            self.bytesPerRow = image.bytesPerRow
            self.isBGRA = (order == .bgra)
            self.channelOrder = order
            self.isSRGBDirectSafe = (image.colorSpace?.name == CGColorSpace.sRGB)
            self.isValid4Channel8Bit = true
        }

        func readRGBA(atX x: Int, y: Int) -> RGBA8Color {
            withExtendedLifetime(cfData) {
                let offset = y * bytesPerRow + x * 4
                let b0 = baseAddress[offset]
                let b1 = baseAddress[offset + 1]
                let b2 = baseAddress[offset + 2]
                let b3 = baseAddress[offset + 3]
                switch channelOrder {
                case .bgra:
                    return RGBA8Color(r: b2, g: b1, b: b0, a: b3)
                case .rgba:
                    return RGBA8Color(r: b0, g: b1, b: b2, a: b3)
                case .argb:
                    return RGBA8Color(r: b1, g: b2, b: b3, a: b0)
                case .abgr:
                    return RGBA8Color(r: b3, g: b2, b: b1, a: b0)
                }
            }
        }
    }

    private var descriptor: DisplayDescriptor
    private var displayImage: CGImage?
    private var mode: OverlayMode
    private weak var controller: CaptureOverlayController?

    private let backdropHostView: OverlayBackdropHostView
    private let hoverChromeView: OverlayHoverChromeView
    private let chromeOverlayView: OverlayChromeCanvasView
    private let dimensionBadgeView: OverlayDimensionBadgeView
    private let magnifierView: OverlayMagnifierView

    private var cachedSelectionBaseCrop: CGImage?
    private var cachedSelectionBaseCropRect: PixelRect?
    private var cachedSelectionEffectImage: CGImage?
    private var intensityPreviewTask: Task<Void, Never>?
    private var lastSelectionChromeDirtyRect: NSRect = .zero

    // History playback image override (cleared immediately if user moves/resizes the selection).
    private var historyOverrideImage: CGImage?
    private var historyOverrideScale: Double?

    // Selection & hover state (display-local top-left logical coordinates)
    private var selectionRect: Rect2D?
    private var hoveredRect: Rect2D?
    private var hoveredWindow: WindowCandidate?
    private var selectedSingleWindow: WindowCandidate?

    // Frozen-screen spatial hover index, hierarchy cycling & 120Hz GPU glide state
    private var hoverIndex: HoverTargetIndex
    private var currentHoverResolution: HoverResolution?
    private var hoverDepthOffset: Int = 0
    private var lastDeepestLayerRect: Rect2D?
    private var hoverGlide = HoverFrameGlide(timeConstantSeconds: 0.022, settleEpsilon: 0.35)
    private var hoverDisplayLink: CADisplayLink?
    private var hoverLastTickUptime: TimeInterval = 0
    private var sameWindowHoldTask: Task<Void, Never>?

    var currentHoveredWindowID: CGWindowID? {
        hoveredWindow?.windowID
    }

    private var cursorLocalPoint: Point2D?
    private var lastMagnifierPixel: (x: Int, y: Int)?
    private var directPixelView: DirectPixelView?
    private var directPixelViewAttempted: Bool = false
    private var singlePixelContext: CGContext?
    private var magnifierCenterColor: RGBA8Color = .black
    private var magnifierPixelCoord: (x: Int, y: Int) = (0, 0)
    private var flashBadgeText: String?
    private var flashBadgeTask: Task<Void, Never>?
    private var historyBannerText: String?

    // Pixel ruler state
    private var isRulerToggleActive: Bool = false
    private var isOptionRulerActive: Bool = false
    private var rulerProbePoint: Point2D?
    private var activeRulerMeasurement: PixelRulerMeasurement?
    private var shiftPressedAlone: Bool = false

    // In-place annotation state (selection-local top-left logical coordinates)
    private var document: AnnotationDocument = AnnotationDocument()
    private var activeTool: AnnotationToolKind = .select
    private var activeColor: RGBA8Color = RGBA8Color(hex: 0xFF3B30)
    private var activeStrokeWidth: Double = 3.0
    private var activeFontSize: Double = 16.0
    private var activeFilled: Bool = false
    private var activeIntensity: Double = 0.65
    private var draftAnnotation: AnnotationElement?
    private var dragMode: SelectionDragMode = .none

    // Inline IME-safe text field
    private var inlineTextField: NSTextField?
    private var editingTextElementID: UUID?
    private var editingTextAnchorSelectionLocal: Point2D?
    private var editingTextColor: RGBA8Color = RGBA8Color(hex: 0xFF3B30)
    private var editingTextFontSize: Double = 16.0
    private var editingTextFilled: Bool = false
    private var preciseWheelAccumulator: Double = 0

    var hasActiveSelection: Bool { selectionRect != nil }

    // Floating Liquid Glass toolbar & placement stability
    private enum ToolbarPlacement {
        case below
        case above
        case insideBottom
    }

    private var floatingToolbar: OverlayFloatingToolbar?
    private var toolbarPlacement: ToolbarPlacement = .below
    private var trackingArea: NSTrackingArea?

    private static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // Cached static CGColor / font / paragraph tokens (zero per-frame allocations at 120Hz)
    private static let liquidBlueSolidCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, 1.0])
        ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 1.0)
    private static let liquidBlueFill12CG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, 0.12])
        ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 0.12)
    private static let liquidBlueFill16CG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, 0.16])
        ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 0.16)
    private static let liquidBlue95CG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, 0.95])
        ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 0.95)
    private static let darkFrostedGlass78CG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [22.0 / 255.0, 24.0 / 255.0, 30.0 / 255.0, 0.84])
        ?? CGColor(red: 22.0 / 255.0, green: 24.0 / 255.0, blue: 30.0 / 255.0, alpha: 0.84)
    private static let glassRim22CG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1.0, 1.0, 1.0, 0.22])
        ?? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
    private static let glassRim50CG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1.0, 1.0, 1.0, 0.50])
        ?? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.50)
    private static let glassRim55CG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1.0, 1.0, 1.0, 0.55])
        ?? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.55)
    private static let handleHaloDarkCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [0.0, 0.0, 0.0, 0.28])
        ?? CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.28)
    private static let pureWhiteCG: CGColor =
        CGColor(colorSpace: sRGBSpace, components: [1.0, 1.0, 1.0, 1.0])
        ?? CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)

    private static let badgeTruncPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        return p
    }()
    private static let statusPillAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
        .foregroundColor: NSColor.white,
        .paragraphStyle: badgeTruncPara
    ]

    private static func liquidBlueCG(alpha: CGFloat = 1.0) -> CGColor {
        if alpha >= 0.99 { return liquidBlueSolidCG }
        return CGColor(colorSpace: sRGBSpace, components: [10.0 / 255.0, 132.0 / 255.0, 1.0, alpha])
            ?? CGColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: alpha)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard let sel = selectionRect?.standardized, !sel.isEmpty else {
            addCursorRect(bounds, cursor: .crosshair)
            return
        }

        let selNS = NSRect(x: sel.x, y: sel.y, width: sel.width, height: sel.height).intersection(bounds)
        let outerCursor: NSCursor = (activeTool == .select && document.elements.isEmpty) ? .crosshair : .arrow

        if selNS.minY > 0 {
            addCursorRect(NSRect(x: 0, y: 0, width: bounds.width, height: selNS.minY), cursor: outerCursor)
        }
        if selNS.maxY < bounds.height {
            addCursorRect(NSRect(x: 0, y: selNS.maxY, width: bounds.width, height: bounds.height - selNS.maxY), cursor: outerCursor)
        }
        if selNS.minX > 0 && selNS.height > 0 {
            addCursorRect(NSRect(x: 0, y: selNS.minY, width: selNS.minX, height: selNS.height), cursor: outerCursor)
        }
        if selNS.maxX < bounds.width && selNS.height > 0 {
            addCursorRect(NSRect(x: selNS.maxX, y: selNS.minY, width: bounds.width - selNS.maxX, height: selNS.height), cursor: outerCursor)
        }

        if !selNS.isEmpty {
            let insideCursor: NSCursor
            switch activeTool {
            case .select:
                insideCursor = .openHand
            case .text:
                insideCursor = .iBeam
            default:
                insideCursor = .crosshair
            }
            addCursorRect(selNS, cursor: insideCursor)
        }
    }

    private var languageOverride: String? {
        controller?.currentConfig.languageOverride
    }

    init(
        frame: NSRect,
        descriptor: DisplayDescriptor,
        displayImage: CGImage,
        mode: OverlayMode,
        controller: CaptureOverlayController
    ) {
        self.descriptor = descriptor
        self.displayImage = displayImage
        self.mode = mode
        self.controller = controller
        self.activeColor = controller.lastUsedColor
        self.activeStrokeWidth = controller.lastUsedStrokeWidth
        self.activeFontSize = controller.lastUsedFontSize
        self.activeFilled = controller.lastUsedFilled
        self.activeIntensity = controller.lastUsedIntensity

        let localBounds = NSRect(origin: .zero, size: frame.size)
        let displayRect2D = Rect2D(x: 0, y: 0, width: Double(frame.size.width), height: Double(frame.size.height))
        self.hoverIndex = HoverTargetIndex(
            displayBounds: displayRect2D,
            windows: controller.hoverWindowEntries(for: descriptor)
        )
        self.backdropHostView = OverlayBackdropHostView(frame: localBounds, displayImage: displayImage)
        self.hoverChromeView = OverlayHoverChromeView(frame: localBounds, backingScale: descriptor.scaleFactor)
        self.chromeOverlayView = OverlayChromeCanvasView(frame: localBounds)
        self.dimensionBadgeView = OverlayDimensionBadgeView()
        self.magnifierView = OverlayMagnifierView(languageOverride: controller.currentConfig.languageOverride)

        super.init(frame: frame)
        wantsLayer = true

        backdropHostView.autoresizingMask = [.width, .height]
        hoverChromeView.autoresizingMask = [.width, .height]
        chromeOverlayView.autoresizingMask = [.width, .height]
        chromeOverlayView.onDraw = { [weak self] ctx, dirtyRect in
            self?.drawChrome(in: ctx, dirtyRect: dirtyRect)
        }

        addSubview(backdropHostView)
        addSubview(hoverChromeView)
        addSubview(chromeOverlayView)
        addSubview(dimensionBadgeView)
        addSubview(magnifierView)

        syncBackdropAndEffectLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    /// Resets and rebinds a warm-pooled `OverlayDisplayView` (preserving its prewarmed `OverlayFloatingToolbar`
    /// when mode & language match) to a fresh frozen display frame in `< 1 ms`.
    func reconfigure(
        frame: NSRect,
        descriptor: DisplayDescriptor,
        displayImage: CGImage,
        mode: OverlayMode,
        controller: CaptureOverlayController
    ) {
        stopHoverDisplayLink()
        sameWindowHoldTask?.cancel()
        sameWindowHoldTask = nil
        flashBadgeTask?.cancel()
        flashBadgeTask = nil
        intensityPreviewTask?.cancel()
        intensityPreviewTask = nil
        removeInlineTextField()

        if self.frame != frame {
            self.frame = frame
        }
        self.descriptor = descriptor
        self.displayImage = displayImage
        self.mode = mode
        self.controller = controller

        self.activeTool = .select
        self.activeColor = controller.lastUsedColor
        self.activeStrokeWidth = controller.lastUsedStrokeWidth
        self.activeFontSize = controller.lastUsedFontSize
        self.activeFilled = controller.lastUsedFilled
        self.activeIntensity = controller.lastUsedIntensity
        self.draftAnnotation = nil
        self.dragMode = .none
        self.document = AnnotationDocument()
        self.preciseWheelAccumulator = 0

        self.selectionRect = nil
        self.hoveredRect = nil
        self.hoveredWindow = nil
        self.selectedSingleWindow = nil
        self.currentHoverResolution = nil
        self.hoverDepthOffset = 0
        self.lastDeepestLayerRect = nil
        self.hoverGlide.reset()

        self.cursorLocalPoint = nil
        self.lastMagnifierPixel = nil
        self.directPixelView = nil
        self.directPixelViewAttempted = false
        self.magnifierCenterColor = .black
        self.magnifierPixelCoord = (0, 0)
        self.flashBadgeText = nil
        self.historyBannerText = nil
        self.historyOverrideImage = nil
        self.historyOverrideScale = nil

        self.isRulerToggleActive = false
        self.isOptionRulerActive = false
        self.rulerProbePoint = nil
        self.activeRulerMeasurement = nil
        self.shiftPressedAlone = false

        self.cachedSelectionBaseCrop = nil
        self.cachedSelectionBaseCropRect = nil
        self.cachedSelectionEffectImage = nil
        self.lastSelectionChromeDirtyRect = .zero
        self.toolbarPlacement = .below

        let localBounds = NSRect(origin: .zero, size: frame.size)
        let displayRect2D = Rect2D(x: 0, y: 0, width: Double(frame.size.width), height: Double(frame.size.height))
        self.hoverIndex = HoverTargetIndex(
            displayBounds: displayRect2D,
            windows: controller.hoverWindowEntries(for: descriptor)
        )

        backdropHostView.reconfigure(frame: localBounds, displayImage: displayImage)
        hoverChromeView.reconfigure(frame: localBounds, backingScale: descriptor.scaleFactor)
        chromeOverlayView.frame = localBounds
        chromeOverlayView.onDraw = { [weak self] ctx, dirtyRect in
            self?.drawChrome(in: ctx, dirtyRect: dirtyRect)
        }
        dimensionBadgeView.reset()
        magnifierView.reconfigure(languageOverride: controller.currentConfig.languageOverride)

        // Reuse prewarmed floating toolbar when mode & language match; otherwise rebuild cleanly on demand.
        if let existingToolbar = floatingToolbar {
            let modeLayoutCompatible = (existingToolbar.toolbarMode == .scrollRegionSelection) == (mode == .scrollRegionSelection)
            if modeLayoutCompatible && existingToolbar.toolbarLanguageOverride == controller.currentConfig.languageOverride {
                existingToolbar.isHidden = true
                existingToolbar.setSecondaryRowAbovePrimary(false)
            } else {
                existingToolbar.removeFromSuperview()
                floatingToolbar = nil
            }
        }

        syncBackdropAndEffectLayers()
        chromeOverlayView.needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    func releaseAllResources(preserveForPool: Bool = false) {
        stopHoverDisplayLink()
        sameWindowHoldTask?.cancel()
        sameWindowHoldTask = nil
        flashBadgeTask?.cancel()
        flashBadgeTask = nil
        intensityPreviewTask?.cancel()
        intensityPreviewTask = nil
        removeInlineTextField()

        if preserveForPool {
            floatingToolbar?.isHidden = true
            floatingToolbar?.setSecondaryRowAbovePrimary(false)
        } else {
            floatingToolbar?.removeFromSuperview()
            floatingToolbar = nil
            chromeOverlayView.onDraw = nil
        }

        backdropHostView.releaseResources()
        hoverChromeView.releaseResources()
        dimensionBadgeView.reset()
        magnifierView.releaseResources()

        displayImage = nil
        directPixelView = nil
        directPixelViewAttempted = false
        singlePixelContext = nil
        cachedSelectionBaseCrop = nil
        cachedSelectionBaseCropRect = nil
        cachedSelectionEffectImage = nil
        historyOverrideImage = nil
        historyOverrideScale = nil
        lastSelectionChromeDirtyRect = .zero

        selectionRect = nil
        hoveredRect = nil
        hoveredWindow = nil
        selectedSingleWindow = nil
        hoverIndex = HoverTargetIndex(displayBounds: .zero, windows: [])
        currentHoverResolution = nil
        hoverDepthOffset = 0
        lastDeepestLayerRect = nil
        hoverGlide.reset()

        cursorLocalPoint = nil
        lastMagnifierPixel = nil
        magnifierCenterColor = .black
        magnifierPixelCoord = (0, 0)
        flashBadgeText = nil
        historyBannerText = nil
        isRulerToggleActive = false
        isOptionRulerActive = false
        rulerProbePoint = nil
        activeRulerMeasurement = nil
        shiftPressedAlone = false

        document = AnnotationDocument()
        activeTool = .select
        draftAnnotation = nil
        dragMode = .none
        preciseWheelAccumulator = 0
        toolbarPlacement = .below
    }

    func refreshOverlayDisplay(chromeDirtyRect: NSRect? = nil, redrawChrome: Bool = true) {
        syncBackdropAndEffectLayers()
        syncMagnifierHUD()
        if redrawChrome {
            if let rect = chromeDirtyRect {
                chromeOverlayView.setNeedsDisplay(rect)
            } else {
                chromeOverlayView.needsDisplay = true
            }
        }
    }

    /// Frame-0 instant cursor hover seed: locks onto the window/element under the cursor BEFORE
    /// the overlay panel composites frame 1 so there is zero dead dim screen and immediate click works.
    func applyInitialCursorHover(at localPt: Point2D) {
        guard selectionRect == nil else { return }
        cursorLocalPoint = localPt
        if shouldShowMagnifier {
            updateMagnifierSample(at: localPt)
        }
        updateHoverTarget(at: localPt, immediate: true)
        syncBackdropAndEffectLayers()
        syncMagnifierHUD()
    }

    /// Runs on VSync (60Hz / 120Hz ProMotion) ONLY while `hoverGlide` is actively gliding, then pauses immediately.
    func handleHoverDisplayLinkTick(_ link: CADisplayLink) {
        guard selectionRect == nil else {
            stopHoverDisplayLink()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = hoverLastTickUptime > 0 ? (now - hoverLastTickUptime) : (1.0 / 60.0)
        hoverLastTickUptime = now

        if hoverGlide.step(deltaSeconds: dt) {
            syncHoverPresentationLayers()
        }
        if !hoverGlide.isAnimating {
            stopHoverDisplayLink()
        }
    }

    private func ensureHoverDisplayLinkRunning() {
        guard selectionRect == nil, hoverGlide.isAnimating else {
            stopHoverDisplayLink()
            return
        }
        if let existing = hoverDisplayLink {
            if existing.isPaused {
                hoverLastTickUptime = ProcessInfo.processInfo.systemUptime
                existing.isPaused = false
            }
            return
        }
        let proxy = OverlayDisplayLinkProxy(owner: self)
        let link = displayLink(target: proxy, selector: #selector(OverlayDisplayLinkProxy.onDisplayLinkTick(_:)))
        hoverLastTickUptime = ProcessInfo.processInfo.systemUptime
        link.add(to: .main, forMode: .common)
        hoverDisplayLink = link
    }

    private func stopHoverDisplayLink() {
        hoverDisplayLink?.invalidate()
        hoverDisplayLink = nil
        hoverLastTickUptime = 0
    }

    private var shouldShowCrosshairs: Bool {
        if inlineTextField != nil || cursorLocalPoint == nil { return false }
        if selectionRect == nil { return true }
        switch dragMode {
        case .creating(_, let moved):
            return moved
        case .resizingSelection:
            return true
        default:
            return false
        }
    }

    private func syncHoverPresentationLayers() {
        let multiUnionLocal = controller?.multiWindowUnionLocalRect(for: descriptor)
        let hasMultiWindows = (controller?.selectedWindowIDs.isEmpty == false)

        if let sel = selectionRect?.standardized, !sel.isEmpty {
            backdropHostView.updateDimMask(cutout: sel, cornerRadius: 0, alpha: 0.48, colorSpace: Self.sRGBSpace)
            hoverChromeView.updateHighlight(rect: nil, cornerRadius: 0, isSubElement: false)
            hoverChromeView.updateCrosshairs(at: cursorLocalPoint, visible: shouldShowCrosshairs)

            let modeTag: String? = isUnclippedSingleWindowSelected ? controller.map { ctrl in
                let key = ctrl.includeWindowShadowOverride
                    ? "overlay.window_mode.shadow_badge"
                    : "overlay.window_mode.rounded_badge"
                return L10n.tr(key, languageOverride: languageOverride)
            } : nil
            dimensionBadgeView.update(
                for: sel,
                in: bounds,
                scaleFactor: descriptor.scaleFactor,
                ownerLabel: selectedSingleWindow?.ownerName,
                windowModeTag: modeTag,
                downscale1x: controller?.downscaleTo1x == true,
                layerBadge: nil
            )
            return
        }

        if hasMultiWindows, let multiUnionLocal {
            backdropHostView.updateDimMask(cutout: multiUnionLocal, cornerRadius: 0, alpha: 0.38, colorSpace: Self.sRGBSpace)
            let hoveredUnselectedWindowRect: Rect2D? = {
                guard let win = hoveredWindow,
                      let selectedIDs = controller?.selectedWindowIDs,
                      !selectedIDs.contains(win.windowID) else {
                    return nil
                }
                return hoverIndex.window(id: UInt32(win.windowID))?.localRect
            }()
            hoverChromeView.updateHighlight(
                rect: hoveredUnselectedWindowRect,
                cornerRadius: hoveredUnselectedWindowRect != nil ? 6.0 : 0,
                isSubElement: false
            )
            hoverChromeView.updateCrosshairs(at: cursorLocalPoint, visible: shouldShowCrosshairs)
            dimensionBadgeView.update(
                for: multiUnionLocal,
                in: bounds,
                scaleFactor: descriptor.scaleFactor,
                ownerLabel: nil,
                windowModeTag: nil,
                downscale1x: controller?.downscaleTo1x == true,
                layerBadge: nil
            )
            return
        }

        let displayRect = hoverGlide.currentRect ?? hoveredRect
        let displayCornerRadius = CGFloat(hoverGlide.currentRect != nil ? hoverGlide.currentCornerRadius : (currentHoverResolution?.visualCornerRadius ?? 0))
        let isSubElement = (currentHoverResolution?.activeKind == .uiElement)

        backdropHostView.updateDimMask(
            cutout: displayRect,
            cornerRadius: displayCornerRadius,
            alpha: 0.38,
            colorSpace: Self.sRGBSpace
        )
        hoverChromeView.updateHighlight(
            rect: displayRect,
            cornerRadius: displayCornerRadius,
            isSubElement: isSubElement
        )
        hoverChromeView.updateCrosshairs(at: cursorLocalPoint, visible: shouldShowCrosshairs)

        // Dimension badge always reports exact logical target dimensions while gliding smoothly with `displayRect`.
        let ownerLabel: String?
        if currentHoverResolution?.activeKind == .fullDisplay {
            ownerLabel = L10n.tr("overlay.hover.full_screen", languageOverride: languageOverride)
        } else {
            ownerLabel = hoveredWindow?.ownerName
        }

        let layerBadge: String?
        if let res = currentHoverResolution, res.stack.count > 1, hoverDepthOffset > 0 {
            layerBadge = "Tab \(res.activeIndex + 1)/\(res.stack.count)"
        } else {
            layerBadge = nil
        }

        if let displayRect, let logicalRect = hoveredRect {
            // Keep badge position synced with `displayRect` and dimensions locked to `logicalRect` for crisp legibility.
            let badgeRect = Rect2D(
                x: displayRect.x,
                y: displayRect.y,
                width: logicalRect.width,
                height: logicalRect.height
            )
            dimensionBadgeView.update(
                for: badgeRect,
                in: bounds,
                scaleFactor: descriptor.scaleFactor,
                ownerLabel: ownerLabel,
                windowModeTag: nil,
                downscale1x: controller?.downscaleTo1x == true,
                layerBadge: layerBadge
            )
        } else {
            dimensionBadgeView.update(
                for: nil,
                in: bounds,
                scaleFactor: descriptor.scaleFactor,
                ownerLabel: nil,
                windowModeTag: nil,
                downscale1x: false,
                layerBadge: nil
            )
        }
    }

    private func syncBackdropAndEffectLayers() {
        syncHoverPresentationLayers()

        let isMovingOrResizingSelection: Bool
        switch dragMode {
        case .movingSelection, .resizingSelection:
            isMovingOrResizingSelection = true
        default:
            isMovingOrResizingSelection = false
        }

        if let sel = selectionRect?.standardized, !sel.isEmpty, !isMovingOrResizingSelection {
            let selCG = CGRect(x: sel.x, y: sel.y, width: sel.width, height: sel.height)
            let effectImg = cachedSelectionEffectImage ?? historyOverrideImage
            backdropHostView.updateSelectionEffect(image: effectImg, frame: selCG, hidden: effectImg == nil)
        } else {
            backdropHostView.updateSelectionEffect(image: nil, frame: .zero, hidden: true)
        }
    }

    private func syncMagnifierHUD() {
        guard shouldShowMagnifier, let cursor = cursorLocalPoint else {
            if !magnifierView.isHidden {
                magnifierView.isHidden = true
            }
            return
        }

        let hudW = OverlayMagnifierView.cardSize.width
        let hudH = OverlayMagnifierView.cardSize.height
        let offset: CGFloat = 18

        var hx = CGFloat(cursor.x) + offset
        var hy = CGFloat(cursor.y) + offset
        if hx + hudW + 8 > bounds.width {
            hx = CGFloat(cursor.x) - hudW - offset
        }
        if hy + hudH + 8 > bounds.height {
            hy = CGFloat(cursor.y) - hudH - offset
        }
        hx = max(8, min(bounds.width - hudW - 8, hx)).rounded()
        hy = max(8, min(bounds.height - hudH - 8, hy)).rounded()

        if magnifierView.frame.origin.x != hx || magnifierView.frame.origin.y != hy {
            magnifierView.setFrameOrigin(NSPoint(x: hx, y: hy))
        }

        let dragPxSize: (w: Int, h: Int)?
        if let sel = selectionRect?.standardized, !sel.isEmpty {
            dragPxSize = (
                w: max(1, Int((sel.width * descriptor.scaleFactor).rounded())),
                h: max(1, Int((sel.height * descriptor.scaleFactor).rounded()))
            )
        } else {
            dragPxSize = nil
        }

        magnifierView.update(
            displayImage: displayImage,
            pixelCoord: magnifierPixelCoord,
            activeDragPixelSize: dragPxSize,
            centerColor: magnifierCenterColor,
            colorFormat: controller?.currentColorFormat ?? .hex,
            languageOverride: languageOverride
        )
        if magnifierView.isHidden {
            magnifierView.isHidden = false
        }
    }

    private func chromeDirtyRect(for rect: Rect2D) -> NSRect {
        let std = rect.standardized
        // Padding covers selection handles (6pt), halo, and border strokes (dimension badge lives on its own GPU view).
        let minX = max(0, CGFloat(std.minX) - 16)
        let minY = max(0, CGFloat(std.minY) - 16)
        let maxX = min(bounds.width, CGFloat(std.maxX) + 16)
        let maxY = min(bounds.height, CGFloat(std.maxY) + 16)
        return NSRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    func clearHoverState() {
        stopHoverDisplayLink()
        sameWindowHoldTask?.cancel()
        sameWindowHoldTask = nil
        cursorLocalPoint = nil
        hoveredRect = nil
        hoveredWindow = nil
        currentHoverResolution = nil
        hoverDepthOffset = 0
        lastDeepestLayerRect = nil
        hoverGlide.reset()
        activeRulerMeasurement = nil
        refreshOverlayDisplay(redrawChrome: isPixelRulerEffective)
    }

    func clearSelection() {
        intensityPreviewTask?.cancel()
        intensityPreviewTask = nil
        removeInlineTextField()
        selectionRect = nil
        selectedSingleWindow = nil
        historyOverrideImage = nil
        historyOverrideScale = nil
        controller?.clearHistoryCursor()
        document = AnnotationDocument()
        activeTool = .select
        cachedSelectionBaseCrop = nil
        cachedSelectionBaseCropRect = nil
        cachedSelectionEffectImage = nil
        lastSelectionChromeDirtyRect = .zero
        historyBannerText = nil
        floatingToolbar?.isHidden = true
        window?.invalidateCursorRects(for: self)

        // Immediately re-lock hover under the current pointer so right-clicking out of a selection
        // lights up the underlying window/element instantaneously without requiring a mouse wiggle.
        if let win = window {
            let winPt = win.convertPoint(fromScreen: NSEvent.mouseLocation)
            let localNS = convert(winPt, from: nil)
            if bounds.contains(localNS) {
                let pt = Point2D(x: Double(localNS.x), y: Double(localNS.y))
                applyInitialCursorHover(at: pt)
                chromeOverlayView.needsDisplay = true
                return
            }
        }
        refreshOverlayDisplay()
    }

    func applyExternalSelection(
        localRect: Rect2D,
        annotations: [AnnotationElement],
        bannerText: String?,
        historyImage: CGImage?,
        historyScale: Double?
    ) {
        stopHoverDisplayLink()
        sameWindowHoldTask?.cancel()
        sameWindowHoldTask = nil
        removeInlineTextField()
        selectionRect = localRect.standardized
        selectedSingleWindow = nil
        historyOverrideImage = historyImage
        historyOverrideScale = historyScale
        document = AnnotationDocument(elements: annotations)
        activeTool = .select
        cachedSelectionBaseCrop = nil
        cachedSelectionBaseCropRect = nil
        historyBannerText = bannerText
        rebuildSelectionEffectCache()
        showOrRepositionToolbar(preserveAnchor: false)
        window?.invalidateCursorRects(for: self)
        refreshOverlayDisplay()
    }

    /// Integrates newly probed AX ancestor rects for `windowID` into the frozen spatial index
    /// and glides smoothly to the refined element with zero full-screen CPU redraw.
    func applyAsyncAXHierarchy(_ localRects: [Rect2D], windowID: CGWindowID, probedLocalPoint: Point2D) {
        let wid32 = UInt32(windowID)
        hoverIndex.markProbed(point: probedLocalPoint, windowID: wid32)
        if !localRects.isEmpty {
            hoverIndex.insertElements(localRects, forWindowID: wid32)
        }
        guard selectionRect == nil else { return }

        let wasHolding = (sameWindowHoldTask != nil)
        sameWindowHoldTask?.cancel()
        sameWindowHoldTask = nil

        guard let curPt = cursorLocalPoint else { return }
        let preferFull = controller?.preferFullWindowHover == true
        let resolved = hoverIndex.resolve(at: curPt, includeSubElements: !preferFull, depthOffset: hoverDepthOffset)
        if wasHolding || resolved.activeRect != hoveredRect || resolved.ownerWindow?.windowID != currentHoverResolution?.ownerWindow?.windowID {
            commitHoverResolution(resolved, immediate: false)
        }
    }

    /// Integrates background BFS pre-scanned structural UI containers for `windowID` into the spatial index.
    func applyPrescannedAXElements(
        _ localRects: [Rect2D],
        windowID: CGWindowID,
        allowImmediateRefinement: Bool
    ) {
        let wid32 = UInt32(windowID)
        hoverIndex.markWindowPrescanned(wid32)
        let inserted = hoverIndex.insertElements(localRects, forWindowID: wid32)
        guard inserted > 0, allowImmediateRefinement, selectionRect == nil, hoverDepthOffset == 0,
              let curPt = cursorLocalPoint,
              controller?.preferFullWindowHover != true else {
            return
        }
        let resolved = hoverIndex.resolve(at: curPt, includeSubElements: true, depthOffset: 0)
        if resolved.ownerWindow?.windowID == wid32 && resolved.activeRect != hoveredRect {
            commitHoverResolution(resolved, immediate: false)
        }
    }

    private func updateHoverTarget(at pt: Point2D, immediate: Bool) {
        guard selectionRect == nil else { return }

        let preferFull = controller?.preferFullWindowHover == true
        let canProbeAX = !preferFull && (controller?.hasAXProbeCapability == true)

        let baseRes = hoverIndex.resolve(at: pt, includeSubElements: !preferFull, depthOffset: 0)
        let prevWindowID = currentHoverResolution?.ownerWindow?.windowID
        let nextWindowID = baseRes.ownerWindow?.windowID

        if nextWindowID != prevWindowID {
            // Crossing to a different window or desktop: reset depth & switch immediately without stale hold.
            sameWindowHoldTask?.cancel()
            sameWindowHoldTask = nil
            hoverDepthOffset = 0
            lastDeepestLayerRect = nil
        } else if hoverDepthOffset > 0,
                  let newDeepest = baseRes.stack.first?.rect,
                  let prevDeepest = lastDeepestLayerRect,
                  !HoverTargetIndex.rectsNearlyEqual(newDeepest, prevDeepest, tolerance: 2.0) {
            hoverDepthOffset = 0
        }

        let resolved = hoverIndex.resolve(at: pt, includeSubElements: !preferFull, depthOffset: hoverDepthOffset)
        lastDeepestLayerRect = resolved.stack.first?.rect

        // Trigger background shallow BFS pre-scan & fast coalesced leaf-hierarchy probe for the hovered window.
        if canProbeAX, let ownerEntry = resolved.ownerWindow, ownerEntry.ownerPID > 0 {
            let wid = CGWindowID(ownerEntry.windowID)
            if !hoverIndex.isWindowPrescanned(ownerEntry.windowID),
               let winCandidate = controller?.windowCandidate(id: wid) {
                hoverIndex.markWindowPrescanned(ownerEntry.windowID)
                controller?.requestBackgroundAXPrescan(for: winCandidate, on: descriptor.id)
            }
            if !hoverIndex.hasProbed(point: pt, windowID: ownerEntry.windowID) {
                let globalPt = Point2D(x: descriptor.globalFrame.x + pt.x, y: descriptor.globalFrame.y + pt.y)
                let winGlobalRect = controller?.windowCandidate(id: wid)?.globalRect
                controller?.requestAsyncAXHover(
                    atGlobalPoint: globalPt,
                    localPoint: pt,
                    displayID: descriptor.id,
                    windowID: wid,
                    ownerPID: pid_t(ownerEntry.ownerPID),
                    windowGlobalRect: winGlobalRect
                )
            }
        }

        // Anti-flash continuity: when moving off an indexed UI sub-element onto an unprobed neighbor
        // inside the SAME window, wait up to 28ms for the fast AX probe before widening to full window.
        // This lets sibling-element transitions glide directly A -> B without jarring full-window flashes.
        let shouldHoldBriefly = !immediate
            && canProbeAX
            && hoverDepthOffset == 0
            && resolved.activeKind == .window
            && currentHoverResolution?.activeKind == .uiElement
            && nextWindowID != nil
            && nextWindowID == prevWindowID
            && !hoverIndex.hasProbed(point: pt, windowID: nextWindowID!)

        if shouldHoldBriefly {
            if sameWindowHoldTask == nil {
                sameWindowHoldTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 28_000_000)
                    guard let self, !Task.isCancelled, self.selectionRect == nil else { return }
                    self.sameWindowHoldTask = nil
                    guard let curPt = self.cursorLocalPoint else { return }
                    let prefer = self.controller?.preferFullWindowHover == true
                    let latest = self.hoverIndex.resolve(at: curPt, includeSubElements: !prefer, depthOffset: self.hoverDepthOffset)
                    self.commitHoverResolution(latest, immediate: false)
                }
            }
            return
        }

        sameWindowHoldTask?.cancel()
        sameWindowHoldTask = nil
        commitHoverResolution(resolved, immediate: immediate)
    }

    private func commitHoverResolution(_ resolved: HoverResolution, immediate: Bool) {
        currentHoverResolution = resolved
        hoveredRect = resolved.activeRect
        hoveredWindow = resolved.ownerWindow.flatMap { controller?.windowCandidate(id: CGWindowID($0.windowID)) }

        hoverGlide.setTarget(
            resolved.activeRect,
            cornerRadius: resolved.visualCornerRadius,
            immediate: immediate
        )
        syncHoverPresentationLayers()
        if hoverGlide.isAnimating {
            ensureHoverDisplayLinkRunning()
        } else {
            stopHoverDisplayLink()
        }
    }

    private func cycleHoverHierarchy(delta: Int) {
        guard selectionRect == nil, let pt = cursorLocalPoint else { return }
        sameWindowHoldTask?.cancel()
        sameWindowHoldTask = nil

        if controller?.preferFullWindowHover == true {
            _ = controller?.togglePreferFullWindowHover()
        }
        let baseRes = hoverIndex.resolve(at: pt, includeSubElements: true, depthOffset: 0)
        guard !baseRes.stack.isEmpty else { return }
        let count = baseRes.stack.count
        if count > 1 {
            hoverDepthOffset = (hoverDepthOffset + delta + count) % count
        } else {
            hoverDepthOffset = 0
        }
        let nextRes = hoverIndex.resolve(at: pt, includeSubElements: true, depthOffset: hoverDepthOffset)
        commitHoverResolution(nextRes, immediate: false)
    }

    private func exitHistoryImageModeIfNeeded() {
        guard historyOverrideImage != nil || historyBannerText != nil else { return }
        historyOverrideImage = nil
        historyOverrideScale = nil
        historyBannerText = nil
        controller?.clearHistoryCursor()
    }

    private var isUnclippedSingleWindowSelected: Bool {
        guard let sel = selectionRect?.standardized,
              let win = selectedSingleWindow,
              let controller else {
            return false
        }
        let globalRect = DisplayGlobalRect(
            x: descriptor.globalFrame.x + sel.x,
            y: descriptor.globalFrame.y + sel.y,
            width: sel.width,
            height: sel.height
        )
        return controller.isUnclippedSingleWindow(win, selectionGlobalRect: globalRect, on: descriptor)
    }

    // MARK: - Vector Chrome Drawing (120Hz GPU-Separated, Zero Background Blit)

    private func drawChrome(in ctx: CGContext, dirtyRect: NSRect) {
        // 1. Multi-window selection outlines when Shift-selecting multiple windows.
        if selectionRect == nil && (controller?.selectedWindowIDs.isEmpty == false) {
            drawMultiWindowHighlights(in: ctx)
        }

        // 2. Inside active selection: crisp live vector annotations, border, and resize handles.
        //    (Background screenshot, dimmed surround, hover highlight, crosshairs, and dimension badge are pure GPU!)
        if let sel = selectionRect?.standardized, !sel.isEmpty {
            let selCG = CGRect(x: sel.x, y: sel.y, width: sel.width, height: sel.height)
            let selLogicalSize = CGSize(width: sel.width, height: sel.height)

            if selCG.intersects(dirtyRect) {
                ctx.saveGState()
                ctx.clip(to: selCG)
                ctx.translateBy(x: selCG.minX, y: selCG.minY)

                for el in document.elements {
                    if AnnotationCanvasRenderer.isPixelMutatingKind(el.kind) || el.kind == .spotlight {
                        continue
                    }
                    if el.id == editingTextElementID || draftAnnotation?.id == el.id {
                        continue
                    }
                    AnnotationCanvasRenderer.drawVectorElement(el, in: ctx, logicalSize: selLogicalSize)
                }

                if let draft = draftAnnotation {
                    if AnnotationCanvasRenderer.isPixelMutatingKind(draft.kind) || draft.kind == .spotlight {
                        if draft.kind == .curtain {
                            AnnotationCanvasRenderer.drawCurtain(draft, in: ctx)
                        } else {
                            let r = draft.rect.standardized
                            let cgR = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
                            ctx.setFillColor(Self.liquidBlueFill16CG)
                            ctx.fill(cgR)
                            ctx.setStrokeColor(Self.liquidBlue95CG)
                            ctx.setLineWidth(1.5)
                            ctx.setLineDash(phase: 0, lengths: [5, 3])
                            ctx.stroke(cgR)
                            ctx.setLineDash(phase: 0, lengths: [])
                        }
                    } else {
                        AnnotationCanvasRenderer.drawVectorElement(draft, in: ctx, logicalSize: selLogicalSize)
                    }
                }

                // Selected annotation handles (shown only in `.select` mode).
                if activeTool == .select, let selected = document.selectedElement, selected.id != editingTextElementID {
                    let shown = (draftAnnotation?.id == selected.id) ? (draftAnnotation ?? selected) : selected
                    drawAnnotationSelectionChrome(shown, in: ctx)
                }

                ctx.restoreGState()
            }

            // Selection border and 8 resize handles.
            drawSelectionChrome(sel, in: ctx)
        }

        // 3. Screen Pixel Ruler live overlay.
        if isPixelRulerEffective, let measurement = activeRulerMeasurement {
            let hEl = measurement.makeHorizontalRulerAnnotation(color: .crimson, strokeWidth: 1.5, fontSize: 11)
            let vEl = measurement.makeVerticalRulerAnnotation(color: .crimson, strokeWidth: 1.5, fontSize: 11)
            AnnotationCanvasRenderer.drawVectorElement(hEl, in: ctx, logicalSize: bounds.size)
            AnnotationCanvasRenderer.drawVectorElement(vEl, in: ctx, logicalSize: bounds.size)
        }

        // 4. Transient feedback banner (color copied / history index / multi-window count).
        if let badge = flashBadgeText ?? historyBannerText ?? multiWindowHintText() {
            drawTopStatusPill(badge, in: ctx)
        }
    }

    private var isPixelRulerEffective: Bool {
        isRulerToggleActive || isOptionRulerActive || activeTool == .ruler
    }

    private var shouldShowMagnifier: Bool {
        if inlineTextField != nil { return false }
        if selectionRect == nil { return true }
        switch dragMode {
        case .creating, .resizingSelection:
            return true
        default:
            return false
        }
    }

    private func drawMultiWindowHighlights(in ctx: CGContext) {
        guard let controller else { return }
        ctx.saveGState()
        for wid in controller.selectedWindowIDs {
            guard let win = controller.windowCandidate(id: wid) else { continue }
            let clipped = win.globalRect.standardized.rawRect.intersection(descriptor.globalFrame.rawRect)
            guard !clipped.isEmpty else { continue }
            let cgR = CGRect(
                x: clipped.x - descriptor.globalFrame.x,
                y: clipped.y - descriptor.globalFrame.y,
                width: clipped.width,
                height: clipped.height
            )
            ctx.setFillColor(Self.liquidBlueFill12CG)
            ctx.fill(cgR)
            ctx.setStrokeColor(Self.glassRim50CG)
            ctx.setLineWidth(3.25)
            ctx.stroke(cgR)
            ctx.setStrokeColor(Self.liquidBlueSolidCG)
            ctx.setLineWidth(1.85)
            ctx.stroke(cgR)
        }
        ctx.restoreGState()
    }

    private func drawSelectionChrome(_ rect: Rect2D, in ctx: CGContext) {
        let cgR = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        // Clamp border stroke slightly inward on edges touching display bounds so full-screen / tiled selections stay crisp on all 4 sides.
        let minX = max(1.0, cgR.minX)
        let minY = max(1.0, cgR.minY)
        let maxX = min(bounds.width - 1.0, cgR.maxX)
        let maxY = min(bounds.height - 1.0, cgR.maxY)
        let strokeR = CGRect(x: minX, y: minY, width: max(1.0, maxX - minX), height: max(1.0, maxY - minY))

        ctx.saveGState()
        // Subtle outer white hairline halo keeps border razor-sharp over both dark and light wallpapers.
        ctx.setStrokeColor(Self.glassRim55CG)
        ctx.setLineWidth(1.0)
        ctx.stroke(strokeR.insetBy(dx: -1.0, dy: -1.0))

        // Crisp luminous Liquid Blue selection border.
        ctx.setStrokeColor(Self.liquidBlueSolidCG)
        ctx.setLineWidth(1.75)
        ctx.stroke(strokeR)

        // 8 crisp white handles with Liquid Blue ring & fast subtle dark halo (zero CPU shadow blur).
        let radius: CGFloat = 4.25
        for handle in SelectionHandle.allCases {
            let pt = selectionHandlePoint(handle, in: rect)
            let hx = max(radius + 1.0, min(bounds.width - radius - 1.0, CGFloat(pt.x)))
            let hy = max(radius + 1.0, min(bounds.height - radius - 1.0, CGFloat(pt.y)))
            let hRect = CGRect(x: hx - radius, y: hy - radius, width: radius * 2, height: radius * 2)
            ctx.setFillColor(Self.handleHaloDarkCG)
            ctx.fillEllipse(in: hRect.insetBy(dx: -1.25, dy: -1.25))
            ctx.setFillColor(Self.pureWhiteCG)
            ctx.fillEllipse(in: hRect)
            ctx.setStrokeColor(Self.liquidBlueSolidCG)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: hRect)
        }
        ctx.restoreGState()
    }

    private func drawTopStatusPill(_ text: String, in ctx: CGContext) {
        let size = (text as NSString).size(withAttributes: Self.statusPillAttrs)
        let maxPillW = max(160.0, bounds.width - 32.0)
        let pillW = min(maxPillW, ceil(size.width) + 28.0)
        let pillH: CGFloat = 30
        let rect = CGRect(x: (bounds.width - pillW) * 0.5, y: 20, width: pillW, height: pillH)
        let path = CGPath(roundedRect: rect, cornerWidth: pillH * 0.5, cornerHeight: pillH * 0.5, transform: nil)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(Self.darkFrostedGlass78CG)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(Self.glassRim22CG)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let textRect = NSRect(
            x: rect.minX + 14,
            y: rect.minY + (pillH - size.height) * 0.5,
            width: max(16, pillW - 28),
            height: ceil(size.height)
        )
        (text as NSString).draw(in: textRect, withAttributes: Self.statusPillAttrs)
    }

    private func drawAnnotationSelectionChrome(_ element: AnnotationElement, in ctx: CGContext) {
        ctx.saveGState()
        if element.kind != .line && element.kind != .arrow && element.kind != .ruler {
            let b = element.boundingBox
            let cgB = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
            ctx.setStrokeColor(Self.liquidBlueSolidCG)
            ctx.setLineWidth(1.25)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(cgB)
            ctx.setLineDash(phase: 0, lengths: [])
        }
        for (_, pt) in annotationHandlePoints(for: element) {
            let hr = CGRect(x: CGFloat(pt.x) - 4, y: CGFloat(pt.y) - 4, width: 8, height: 8)
            ctx.setFillColor(Self.handleHaloDarkCG)
            ctx.fillEllipse(in: hr.insetBy(dx: -1.1, dy: -1.1))
            ctx.setFillColor(Self.pureWhiteCG)
            ctx.fillEllipse(in: hr)
            ctx.setStrokeColor(Self.liquidBlueSolidCG)
            ctx.setLineWidth(1.4)
            ctx.strokeEllipse(in: hr)
        }
        ctx.restoreGState()
    }

    // MARK: - Pointer Events

    override func mouseEntered(with event: NSEvent) {
        let pt = localPoint(from: event)
        guard bounds.contains(NSPoint(x: pt.x, y: pt.y)) else { return }
        if selectionRect != nil || controller?.hasAnyActiveSelection == false {
            controller?.activateDisplay(descriptor.id)
        }
        // Immediately lock hover when crossing monitor seams so there is zero dead frame.
        if selectionRect == nil && controller?.hasAnyActiveSelection == false {
            applyInitialCursorHover(at: pt)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = localPoint(from: event)
        guard bounds.contains(NSPoint(x: pt.x, y: pt.y)) else { return }
        if selectionRect != nil || controller?.hasAnyActiveSelection == false {
            controller?.activateDisplay(descriptor.id)
        }
        cursorLocalPoint = pt

        // Fast path: once a selection exists and ruler is off, skip magnifier sampling and all redraws!
        if selectionRect != nil && !isPixelRulerEffective {
            return
        }

        let oldRuler = activeRulerMeasurement

        if shouldShowMagnifier {
            updateMagnifierSample(at: pt)
        }

        if isPixelRulerEffective {
            rulerProbePoint = pt
            updateRulerMeasurement(at: pt)
        }

        if selectionRect == nil {
            updateHoverTarget(at: pt, immediate: false)
            hoverChromeView.updateCrosshairs(at: pt, visible: shouldShowCrosshairs)
        }

        // Hover border, dim cutout, crosshairs, dimension badge, and loupe are 100% GPU-composited!
        // Only redraw the full-screen vector chrome canvas if the Screen Pixel Ruler measurement changed.
        let rulerChanged = isPixelRulerEffective && activeRulerMeasurement != oldRuler
        syncMagnifierHUD()
        if rulerChanged {
            chromeOverlayView.needsDisplay = true
        }
    }

    private func triggerPrimaryConfirmAction() {
        if mode == .scrollRegionSelection {
            triggerAction(.startScroll)
        } else if mode == .ocrRegionSelection {
            triggerAction(.runOCR)
        } else {
            triggerAction(.copy)
        }
    }

    override func mouseDown(with event: NSEvent) {
        shiftPressedAlone = false
        controller?.activateDisplay(descriptor.id)
        window?.makeFirstResponder(self)

        let pt = localPoint(from: event)
        let mods = event.modifierFlags.intersection(Self.relevantModifiers)
        cursorLocalPoint = pt
        if shouldShowMagnifier {
            updateMagnifierSample(at: pt)
        }

        let wasEditingInlineText = (inlineTextField != nil)
        if wasEditingInlineText {
            commitInlineTextIfNeeded()
        }

        // If the user clicked on the canvas to finish typing in Text mode, commit cleanly without immediately opening a second field.
        if wasEditingInlineText && activeTool == .text {
            return
        }

        // Screen Pixel Ruler click-to-imprint when active inside an existing selection.
        if isPixelRulerEffective, let sel = selectionRect?.standardized, sel.contains(pt) {
            if let measurement = activeRulerMeasurement ?? measureRuler(at: pt) {
                stampRulerMeasurement(measurement, intoSelection: sel, stampBothAxes: mods.contains(.shift))
                return
            }
        }

        // Case A: No selection yet -> start drag selection OR Shift-click multi-window OR single-click window.
        if selectionRect == nil {
            if mods.contains(.shift) {
                let globalPt = Point2D(x: descriptor.globalFrame.x + pt.x, y: descriptor.globalFrame.y + pt.y)
                if let win = controller?.windowCandidate(atGlobalPoint: globalPt) {
                    controller?.toggleMultiWindowSelection(win.windowID)
                    return
                }
            }
            controller?.clearMultiWindowSelection()
            exitHistoryImageModeIfNeeded()
            dragMode = .creating(anchor: pt, didDragBeyondThreshold: false)
            return
        }

        guard let sel = selectionRect?.standardized else { return }

        // Double-click inside selection:
        // - In `.select` or `.text` mode, double-clicking an existing `.text` annotation re-opens it for editing.
        // - In `.select` mode only, double-clicking confirms/copies the screenshot cleanly.
        // - While ANY drawing/annotation tool is active (`activeTool != .select`), rapid clicks or strokes NEVER close the overlay!
        if event.clickCount >= 2 && sel.contains(pt) {
            let selPt = Point2D(x: pt.x - sel.x, y: pt.y - sel.y)
            let hitElement = document.hitTest(point: selPt, tolerance: 8).flatMap { document.element(id: $0) }
            let outcome = OverlayInteractionPolicy.evaluateDoubleClick(
                activeTool: activeTool,
                isEditingInlineText: false,
                hitElementKind: hitElement?.kind,
                allowConfirmOnNonTextHit: true
            )
            switch outcome {
            case .editExistingText:
                if let el = hitElement {
                    beginInlineTextEditor(existingElement: el, selectionLocalAnchor: Point2D(x: el.rect.minX, y: el.rect.minY))
                    return
                }
            case .confirmPrimaryAction:
                triggerPrimaryConfirmAction()
                return
            case .ignoreForToolInteraction:
                break
            }
        }

        // Case B: Resize handle of selection box.
        // In drawing modes, only grab handles near/outside the outer edge so starting an annotation near a corner inside `sel` never hijacks the stroke.
        let handleTolerance = (activeTool == .select) ? 8.5 : 6.0
        let innerDrawRect = Rect2D(
            x: sel.x + 4,
            y: sel.y + 4,
            width: max(0, sel.width - 8),
            height: max(0, sel.height - 8)
        )
        if let handle = hitTestSelectionHandle(at: pt, in: sel, tolerance: handleTolerance),
           (activeTool == .select || !innerDrawRect.contains(pt)) {
            selectedSingleWindow = nil
            exitHistoryImageModeIfNeeded()
            dragMode = .resizingSelection(handle: handle, originalRect: sel)
            lastSelectionChromeDirtyRect = chromeDirtyRect(for: sel)
            floatingToolbar?.isHidden = true
            refreshOverlayDisplay(redrawChrome: false)
            return
        }

        // Case C: Inside selection box.
        if sel.contains(pt) {
            let selPt = Point2D(x: pt.x - sel.x, y: pt.y - sel.y)

            if activeTool == .select {
                // Hit-test existing annotation handle / body first; otherwise drag selection box.
                if let selectedEl = document.selectedElement,
                   let annHandle = hitTestAnnotationHandle(for: selectedEl, at: selPt) {
                    dragMode = .resizingAnnotation(id: selectedEl.id, handle: annHandle, snapshot: selectedEl)
                    draftAnnotation = selectedEl
                    return
                }
                if let hitID = document.hitTest(point: selPt, tolerance: 8),
                   let hitEl = document.element(id: hitID) {
                    document.selectedID = hitID
                    dragMode = .movingAnnotation(id: hitID, startMouse: selPt, snapshot: hitEl)
                    draftAnnotation = hitEl
                    NSCursor.closedHand.set()
                    refreshOverlayDisplay(chromeDirtyRect: chromeDirtyRect(for: sel))
                    return
                }
                document.selectedID = nil
                selectedSingleWindow = nil
                exitHistoryImageModeIfNeeded()
                dragMode = .movingSelection(startMouse: pt, originalRect: sel)
                lastSelectionChromeDirtyRect = chromeDirtyRect(for: sel)
                floatingToolbar?.isHidden = true
                NSCursor.closedHand.set()
                refreshOverlayDisplay(chromeDirtyRect: lastSelectionChromeDirtyRect)
                return
            }

            beginAnnotationInteraction(atSelectionLocal: selPt, modifiers: mods)
            return
        }

        // Case D: Clicked outside selection box -> guard against wiping selection when annotations exist OR a drawing tool is armed!
        if !document.elements.isEmpty || activeTool != .select {
            if document.selectedID != nil {
                document.selectedID = nil
                refreshOverlayDisplay(chromeDirtyRect: chromeDirtyRect(for: sel))
            }
            return
        }

        clearSelection()
        dragMode = .creating(anchor: pt, didDragBeyondThreshold: false)
    }

    override func mouseDragged(with event: NSEvent) {
        shiftPressedAlone = false
        let pt = clampedLocalPoint(from: event)
        cursorLocalPoint = pt
        if shouldShowMagnifier {
            updateMagnifierSample(at: pt)
        }

        let mods = event.modifierFlags.intersection(Self.relevantModifiers)
        let shiftHeld = mods.contains(.shift)
        let altHeld = mods.contains(.option)
        let displayBounds = Rect2D(x: 0, y: 0, width: Double(bounds.width), height: Double(bounds.height))

        switch dragMode {
        case .none:
            break

        case .creating(let anchor, var moved):
            let prevDirty = lastSelectionChromeDirtyRect
            if !moved && anchor.distance(to: pt) >= 4.0 {
                moved = true
                dragMode = .creating(anchor: anchor, didDragBeyondThreshold: true)
                stopHoverDisplayLink()
                sameWindowHoldTask?.cancel()
                sameWindowHoldTask = nil
                controller?.cancelPendingAXHover()
                controller?.clearSelectionsOnOtherDisplays(except: descriptor.id)
                floatingToolbar?.isHidden = true
            }
            if moved {
                let nextSel = SelectionSnapper.dragRect(
                    anchor: anchor,
                    current: pt,
                    lockSquare: shiftHeld,
                    centerAnchored: altHeld,
                    scaleFactor: descriptor.scaleFactor,
                    bounds: displayBounds
                )
                selectionRect = nextSel
                let nextDirty = chromeDirtyRect(for: nextSel)
                let combinedDirty = prevDirty.isEmpty ? nil : prevDirty.union(nextDirty)
                lastSelectionChromeDirtyRect = nextDirty
                refreshOverlayDisplay(chromeDirtyRect: combinedDirty)
            } else {
                hoverChromeView.updateCrosshairs(at: pt, visible: shouldShowCrosshairs)
                syncMagnifierHUD()
            }

        case .movingSelection(let startMouse, let original):
            let prevDirty = lastSelectionChromeDirtyRect
            let dxPx = Int(((pt.x - startMouse.x) * descriptor.scaleFactor).rounded())
            let dyPx = Int(((pt.y - startMouse.y) * descriptor.scaleFactor).rounded())
            let nextSel = SelectionSnapper.nudge(
                original,
                dxPixels: dxPx,
                dyPixels: dyPx,
                scaleFactor: descriptor.scaleFactor,
                bounds: displayBounds
            )
            selectionRect = nextSel
            let nextDirty = chromeDirtyRect(for: nextSel)
            let combinedDirty = prevDirty.isEmpty ? nextDirty : prevDirty.union(nextDirty)
            lastSelectionChromeDirtyRect = nextDirty
            // Defer CoreImage / SmartErase cache rebuild until mouseUp so dragging stays locked at 120Hz!
            refreshOverlayDisplay(chromeDirtyRect: combinedDirty)

        case .resizingSelection(let handle, let original):
            let prevDirty = lastSelectionChromeDirtyRect
            let nextSel = resizeSelectionRect(original, handle: handle, to: pt, bounds: displayBounds)
            selectionRect = nextSel
            let nextDirty = chromeDirtyRect(for: nextSel)
            let combinedDirty = prevDirty.isEmpty ? nextDirty : prevDirty.union(nextDirty)
            lastSelectionChromeDirtyRect = nextDirty
            // Defer CoreImage / SmartErase cache rebuild until mouseUp!
            refreshOverlayDisplay(chromeDirtyRect: combinedDirty)

        case .drawingAnnotation(let anchor):
            guard let sel = selectionRect?.standardized, var draft = draftAnnotation else { return }
            let selPt = clampPoint(Point2D(x: pt.x - sel.x, y: pt.y - sel.y), to: sel)
            switch draft.kind {
            case .freehand, .highlighter:
                if let last = draft.points.last, last.distance(to: selPt) >= 1.5 {
                    draft.points.append(selPt)
                }
            case .line, .arrow:
                draft.endPoint = shiftHeld ? snappedLineEnd(from: anchor, to: selPt) : selPt
            default:
                let selBounds = Rect2D(x: 0, y: 0, width: sel.width, height: sel.height)
                draft.rect = SelectionSnapper.dragRect(
                    anchor: anchor,
                    current: selPt,
                    lockSquare: shiftHeld,
                    centerAnchored: altHeld,
                    scaleFactor: descriptor.scaleFactor,
                    bounds: selBounds
                )
                if draft.kind == .curtain {
                    draft.isHorizontal = draft.rect.width >= draft.rect.height
                }
            }
            draftAnnotation = draft
            refreshOverlayDisplay(chromeDirtyRect: chromeDirtyRect(for: sel))

        case .movingAnnotation(_, let startMouse, let snapshot):
            guard let sel = selectionRect?.standardized else { return }
            let selPt = Point2D(x: pt.x - sel.x, y: pt.y - sel.y)
            let dx = selPt.x - startMouse.x
            let dy = selPt.y - startMouse.y
            var updated = snapshot
            updated.rect = snapshot.rect.offsetBy(dx: dx, dy: dy)
            updated.startPoint = snapshot.startPoint.offset(dx: dx, dy: dy)
            updated.endPoint = snapshot.endPoint.offset(dx: dx, dy: dy)
            if !snapshot.points.isEmpty {
                updated.points = snapshot.points.map { $0.offset(dx: dx, dy: dy) }
            }
            draftAnnotation = updated
            refreshOverlayDisplay(chromeDirtyRect: chromeDirtyRect(for: sel))

        case .resizingAnnotation(_, let handle, let snapshot):
            guard let sel = selectionRect?.standardized else { return }
            let selPt = clampPoint(Point2D(x: pt.x - sel.x, y: pt.y - sel.y), to: sel)
            draftAnnotation = AnnotationDocument.resizedElement(snapshot, handle: handle, to: selPt)
            refreshOverlayDisplay(chromeDirtyRect: chromeDirtyRect(for: sel))
        }
    }

    override func mouseUp(with event: NSEvent) {
        controller?.lastPointerUpUptime = ProcessInfo.processInfo.systemUptime
        let currentDrag = dragMode
        dragMode = .none

        switch currentDrag {
        case .none:
            break

        case .creating(_, let moved):
            if !moved {
                // Single click without drag -> snap crisply to exact logical hovered target (never mid-glide rect)!
                if let hRect = hoveredRect, hRect.width >= 4, hRect.height >= 4 {
                    stopHoverDisplayLink()
                    sameWindowHoldTask?.cancel()
                    sameWindowHoldTask = nil
                    controller?.cancelPendingAXHover()
                    controller?.clearSelectionsOnOtherDisplays(except: descriptor.id)
                    selectionRect = hRect.standardized
                    selectedSingleWindow = (currentHoverResolution?.activeKind == .window) ? hoveredWindow : nil
                    if mode == .ocrRegionSelection {
                        triggerAction(.runOCR)
                        return
                    }
                    if mode == .scrollRegionSelection {
                        triggerAction(.startScroll)
                        return
                    }
                    showOrRepositionToolbar(preserveAnchor: false)
                    window?.invalidateCursorRects(for: self)
                    refreshOverlayDisplay()
                }
            } else if let sel = selectionRect?.standardized, sel.width >= 4, sel.height >= 4 {
                if mode == .ocrRegionSelection {
                    triggerAction(.runOCR)
                    return
                }
                if mode == .scrollRegionSelection {
                    triggerAction(.startScroll)
                    return
                }
                showOrRepositionToolbar(preserveAnchor: false)
                window?.invalidateCursorRects(for: self)
                refreshOverlayDisplay()
            } else {
                selectionRect = nil
                window?.invalidateCursorRects(for: self)
                refreshOverlayDisplay()
            }

        case .movingSelection, .resizingSelection:
            rebuildSelectionEffectCache()
            showOrRepositionToolbar(preserveAnchor: false)
            window?.invalidateCursorRects(for: self)
            refreshOverlayDisplay()

        case .drawingAnnotation:
            guard let draft = draftAnnotation else { return }
            draftAnnotation = nil
            let isMeaningful: Bool
            switch draft.kind {
            case .line, .arrow:
                isMeaningful = draft.startPoint.distance(to: draft.endPoint) >= 3.0
            case .freehand, .highlighter:
                isMeaningful = draft.points.count >= 2
            default:
                isMeaningful = draft.rect.width >= 3.0 && draft.rect.height >= 3.0
            }
            if isMeaningful {
                document.add(draft)
                if AnnotationCanvasRenderer.isPixelMutatingKind(draft.kind) || draft.kind == .spotlight {
                    rebuildSelectionEffectCache()
                }
                floatingToolbar?.refreshState()
                window?.invalidateCursorRects(for: self)
            }
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))

        case .movingAnnotation(_, _, let snapshot), .resizingAnnotation(_, _, let snapshot):
            guard let updated = draftAnnotation else { return }
            draftAnnotation = nil
            if updated != snapshot {
                document.update(updated)
                if AnnotationCanvasRenderer.isPixelMutatingKind(updated.kind) || updated.kind == .spotlight {
                    rebuildSelectionEffectCache()
                }
                floatingToolbar?.refreshState()
            }
            window?.invalidateCursorRects(for: self)
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if inlineTextField != nil {
            commitInlineTextIfNeeded()
            return
        }
        if selectionRect != nil && activeTool != .select {
            selectAnnotationTool(.select)
            return
        }
        if selectionRect != nil {
            clearSelection()
            return
        }
        if controller?.selectedWindowIDs.isEmpty == false {
            controller?.clearMultiWindowSelection()
            return
        }
        controller?.handleCancel()
    }

    override func scrollWheel(with event: NSEvent) {
        guard selectionRect != nil else { return }
        if event.hasPreciseScrollingDeltas {
            if event.phase == .began || event.phase == .ended || event.phase == .cancelled {
                preciseWheelAccumulator = 0
            }
            guard event.momentumPhase.isEmpty else { return }
            preciseWheelAccumulator += Double(event.scrollingDeltaY)
            if abs(preciseWheelAccumulator) >= 14.0 {
                let dir = preciseWheelAccumulator > 0 ? 1.0 : -1.0
                preciseWheelAccumulator = 0
                adjustActiveSize(delta: dir)
            }
        } else if abs(event.scrollingDeltaY) > 0.05 {
            adjustActiveSize(delta: event.scrollingDeltaY > 0 ? 1 : -1)
        }
    }

    // MARK: - Keyboard & Modifier Handling (IME-Safe)

    func shouldSwallowSyntheticKeyEvent(_ event: NSEvent) -> Bool {
        guard !(window?.firstResponder is NSTextView) else { return false }
        return SyntheticKeyEventFilter.shouldSwallow(
            event: event,
            lastPointerUpUptime: controller?.lastPointerUpUptime
        )
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if shouldSwallowSyntheticKeyEvent(event) {
            return true
        }
        if handleCommandKeyEquivalent(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Handles Command shortcuts (`⌘C`, `⌘Z`, `⇧⌘Z`, `⌘S`, `⌘T`, `⌘E`) before `NSApp.mainMenu`
    /// (`Edit → Copy / Undo / Redo`) can swallow them, while preserving full IME and field-editor shortcuts
    /// when an inline text annotation is actively being typed.
    func handleCommandKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        if window?.firstResponder is NSTextView {
            return false
        }
        if shouldSwallowSyntheticKeyEvent(event) {
            return false
        }

        let mods = event.modifierFlags.intersection(Self.relevantModifiers)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let hasSelection = (selectionRect != nil) || (controller?.selectedWindowIDs.isEmpty == false)

        if mods == .command {
            switch chars {
            case "z":
                performUndo()
                return true
            case "c":
                if hasSelection {
                    triggerAction(.copy)
                    return true
                }
                if let hovered = hoveredRect {
                    stopHoverDisplayLink()
                    selectionRect = hovered
                    selectedSingleWindow = (currentHoverResolution?.activeKind == .window) ? hoveredWindow : nil
                    triggerAction(.copy)
                    return true
                }
            case "s":
                if hasSelection {
                    triggerAction(.save)
                    return true
                }
            case "t":
                if hasSelection {
                    triggerAction(.pin)
                    return true
                }
            case "e":
                if hasSelection {
                    triggerAction(.openEditor)
                    return true
                }
            default:
                break
            }
        } else if mods == [.command, .shift] && chars == "z" {
            performRedo()
            return true
        }
        return false
    }

    @objc func copy(_ sender: Any?) {
        if SyntheticKeyEventFilter.isCurrentAppEventSynthetic(lastPointerUpUptime: controller?.lastPointerUpUptime) {
            return
        }
        let hasSelection = (selectionRect != nil) || (controller?.selectedWindowIDs.isEmpty == false)
        if hasSelection {
            triggerAction(.copy)
        } else if let hovered = hoveredRect {
            stopHoverDisplayLink()
            selectionRect = hovered
            selectedSingleWindow = (currentHoverResolution?.activeKind == .window) ? hoveredWindow : nil
            triggerAction(.copy)
        }
    }

    @objc func undo(_ sender: Any?) {
        performUndo()
    }

    @objc func redo(_ sender: Any?) {
        performRedo()
    }

    override func flagsChanged(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(Self.relevantModifiers)

        // Track clean Shift press/release to cycle color format without conflicting with Shift+drag/click or Caps Lock.
        if mods == .shift {
            shiftPressedAlone = true
        } else if shiftPressedAlone && !mods.contains(.shift) {
            shiftPressedAlone = false
            if selectionRect == nil {
                let nextFmt = controller?.cycleColorFormat() ?? .hex
                showFlashBadge(
                    L10n.format(
                        "overlay.color.format_switched",
                        languageOverride: languageOverride,
                        nextFmt.rawValue.uppercased()
                    )
                )
                refreshOverlayDisplay()
            }
        } else if !mods.isEmpty {
            shiftPressedAlone = false
        }

        // Hold Option to engage live Screen Pixel Ruler (unless mid-drag center-anchoring a selection).
        let isDraggingRect: Bool
        switch dragMode {
        case .creating, .drawingAnnotation:
            isDraggingRect = true
        default:
            isDraggingRect = false
        }
        let optionNow = mods.contains(.option) && !isDraggingRect
        if optionNow != isOptionRulerActive {
            isOptionRulerActive = optionNow
            if optionNow, let pt = cursorLocalPoint {
                rulerProbePoint = pt
                updateRulerMeasurement(at: pt)
            } else if !isPixelRulerEffective {
                activeRulerMeasurement = nil
            }
            refreshOverlayDisplay()
        }
    }

    override func keyDown(with event: NSEvent) {
        shiftPressedAlone = false

        // STRICT IME safety: if the inline text editor is active, never steal keystrokes!
        if let textView = window?.firstResponder as? NSTextView {
            if textView.hasMarkedText() {
                super.keyDown(with: event)
                return
            }
            super.keyDown(with: event)
            return
        }

        if shouldSwallowSyntheticKeyEvent(event) {
            return
        }

        // Mask strictly to command/option/control/shift so Caps Lock & Numpad never break shortcuts.
        let mods = event.modifierFlags.intersection(Self.relevantModifiers)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let hasMultiWindow = controller?.selectedWindowIDs.isEmpty == false

        // Command shortcuts
        if mods == .command {
            switch chars {
            case "z":
                performUndo()
                return
            case "c":
                if selectionRect != nil || hasMultiWindow {
                    triggerAction(.copy)
                    return
                }
            case "s":
                if selectionRect != nil || hasMultiWindow {
                    triggerAction(.save)
                    return
                }
            case "t":
                if selectionRect != nil || hasMultiWindow {
                    triggerAction(.pin)
                    return
                }
            case "e":
                if selectionRect != nil || hasMultiWindow {
                    triggerAction(.openEditor)
                    return
                }
            default:
                break
            }
        } else if mods == [.command, .shift] && chars == "z" {
            performRedo()
            return
        }

        // Escape
        if event.keyCode == 53 {
            controller?.handleCancel()
            return
        }

        // Tab / Shift+Tab before selection: cycle smoothly through nested UI hierarchy
        // (`Element -> Parent -> Panel -> Window -> Full Screen`) just like Snipaste!
        if event.keyCode == 48 && (mods.isEmpty || mods == .shift) && selectionRect == nil {
            cycleHoverHierarchy(delta: mods.contains(.shift) ? -1 : 1)
            return
        }

        // Enter / Numpad Enter
        if (event.keyCode == 36 || event.keyCode == 76) && mods.isEmpty {
            if selectionRect != nil || hasMultiWindow {
                switch mode {
                case .scrollRegionSelection:
                    triggerAction(.startScroll)
                case .ocrRegionSelection:
                    triggerAction(.runOCR)
                case .standardCapture:
                    triggerAction(.copy)
                }
                return
            } else if let hovered = hoveredRect {
                stopHoverDisplayLink()
                selectionRect = hovered
                selectedSingleWindow = (currentHoverResolution?.activeKind == .window) ? hoveredWindow : nil
                triggerAction(mode == .scrollRegionSelection ? .startScroll : (mode == .ocrRegionSelection ? .runOCR : .copy))
                return
            }
        }

        // Delete / Backspace removes selected annotation
        if (event.keyCode == 51 || event.keyCode == 117) && document.selectedID != nil {
            if let id = document.selectedID, document.remove(id: id) {
                rebuildSelectionEffectCache()
                floatingToolbar?.refreshState()
                refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
                return
            }
        }

        // Arrow keys & WASD: Pixel Ruler step, selected annotation nudge, or selection 1px/10px nudge/resize!
        if let direction = nudgeDirection(for: event, mods: mods) {
            let stepPx = mods.contains(.shift) ? 10 : 1
            if isPixelRulerEffective {
                nudgeRulerProbe(direction: direction, pixels: stepPx)
                return
            }
            // Arrow keys nudge selected annotation when an annotation is selected (without Control).
            if selectionRect != nil,
               !mods.contains(.control),
               let selectedID = document.selectedID {
                let stepLogical = Double(stepPx) / descriptor.scaleFactor
                let dx: Double = direction == .left ? -stepLogical : (direction == .right ? stepLogical : 0)
                let dy: Double = direction == .up ? -stepLogical : (direction == .down ? stepLogical : 0)
                if document.move(id: selectedID, dx: dx, dy: dy) {
                    if let el = document.element(id: selectedID),
                       (AnnotationCanvasRenderer.isPixelMutatingKind(el.kind) || el.kind == .spotlight) {
                        rebuildSelectionEffectCache()
                    }
                    floatingToolbar?.refreshState()
                    refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
                    return
                }
            }
            if let sel = selectionRect {
                selectedSingleWindow = nil
                exitHistoryImageModeIfNeeded()
                let displayBounds = Rect2D(x: 0, y: 0, width: Double(bounds.width), height: Double(bounds.height))
                if mods.contains(.control) {
                    let edge: SelectionEdge
                    switch direction {
                    case .left: edge = .left
                    case .right: edge = .right
                    case .up: edge = .top
                    case .down: edge = .bottom
                    }
                    selectionRect = SelectionSnapper.resizeEdge(
                        sel,
                        edge: edge,
                        outwardPixels: stepPx,
                        scaleFactor: descriptor.scaleFactor,
                        bounds: displayBounds
                    )
                } else {
                    selectionRect = SelectionSnapper.nudge(
                        sel,
                        direction: direction,
                        pixels: stepPx,
                        scaleFactor: descriptor.scaleFactor,
                        bounds: displayBounds
                    )
                }
                rebuildSelectionEffectCache()
                showOrRepositionToolbar(preserveAnchor: false)
                window?.invalidateCursorRects(for: self)
                refreshOverlayDisplay()
                return
            }
        }

        // Option + 1..9 adjusts intensity for mosaic / blur / spotlight / curtain.
        if mods == .option, let digit = Int(chars), digit >= 1, digit <= 9 {
            activeIntensity = Double(digit) / 10.0
            controller?.lastUsedIntensity = activeIntensity
            if let id = document.selectedID,
               let el = document.element(id: id),
               (AnnotationCanvasRenderer.isPixelMutatingKind(el.kind) || el.kind == .spotlight) {
                if document.setIntensity(id: id, intensity: activeIntensity) {
                    rebuildSelectionEffectCache()
                }
            }
            floatingToolbar?.refreshState()
            showFlashBadge(L10n.format("overlay.strength.badge", languageOverride: languageOverride, digit * 10))
            refreshOverlayDisplay()
            return
        }

        // Single-key shortcuts (no Command/Option/Control modifier)
        if mods.isEmpty || mods == .shift {
            switch chars {
            case "c":
                if mods.isEmpty {
                    let fmt = controller?.currentColorFormat ?? .hex
                    let formatted = ColorFormatter.format(magnifierCenterColor, as: fmt)
                    controller?.notifyColorCopied(formatted)
                    showFlashBadge(L10n.format("overlay.color.copied", languageOverride: languageOverride, formatted))
                    return
                }
            case "r":
                if mods.isEmpty {
                    isRulerToggleActive.toggle()
                    if isRulerToggleActive, let pt = cursorLocalPoint {
                        rulerProbePoint = pt
                        updateRulerMeasurement(at: pt)
                    } else if !isPixelRulerEffective {
                        activeRulerMeasurement = nil
                    }
                    floatingToolbar?.refreshState()
                    refreshOverlayDisplay()
                    return
                }
            case "t":
                if mods.isEmpty && selectionRect != nil {
                    selectAnnotationTool(.text)
                    return
                }
            case "p":
                if mods.isEmpty && (selectionRect != nil || hasMultiWindow) {
                    triggerAction(.pin)
                    return
                }
            case ",":
                controller?.stepHistory(delta: -1)
                return
            case ".":
                controller?.stepHistory(delta: 1)
                return
            default:
                if mods.isEmpty && selectionRect != nil {
                    let toolShortcut: AnnotationToolKind?
                    switch chars {
                    case "v": toolShortcut = .select
                    case "1": toolShortcut = .rectangle
                    case "2": toolShortcut = .ellipse
                    case "3": toolShortcut = .line
                    case "4": toolShortcut = .arrow
                    case "5": toolShortcut = .freehand
                    case "6": toolShortcut = .highlighter
                    case "7": toolShortcut = .text
                    case "8": toolShortcut = .stepCounter
                    case "9": toolShortcut = .mosaic
                    case "0": toolShortcut = .gaussianBlur
                    default: toolShortcut = nil
                    }
                    if let kind = toolShortcut {
                        selectAnnotationTool(kind)
                        return
                    }
                }
            }
        }
    }

    // MARK: - Inline IME-Safe Text Field

    private func beginInlineTextEditor(existingElement: AnnotationElement?, selectionLocalAnchor: Point2D) {
        guard let sel = selectionRect?.standardized else { return }
        removeInlineTextField()
        editingTextElementID = existingElement?.id
        editingTextAnchorSelectionLocal = selectionLocalAnchor
        editingTextColor = existingElement?.color ?? activeColor
        editingTextFontSize = existingElement?.fontSize ?? activeFontSize
        editingTextFilled = existingElement?.filled ?? activeFilled

        let fontSize = CGFloat(editingTextFontSize)
        let viewX = CGFloat(sel.x + selectionLocalAnchor.x)
        let viewY = CGFloat(sel.y + selectionLocalAnchor.y)

        let tf = NSTextField(frame: NSRect(x: viewX, y: viewY, width: 140, height: max(28, fontSize * 1.6)))
        tf.stringValue = existingElement?.text ?? ""
        tf.placeholderString = L10n.tr("tool.text_placeholder", languageOverride: languageOverride)
        tf.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        tf.textColor = AnnotationCanvasRenderer.nsColor(from: editingTextColor)
        tf.usesSingleLineMode = false
        tf.cell?.wraps = true
        tf.cell?.isScrollable = false
        tf.lineBreakMode = .byWordWrapping
        tf.isBordered = false
        tf.drawsBackground = true
        tf.backgroundColor = NSColor(srgbRed: 22.0 / 255.0, green: 24.0 / 255.0, blue: 30.0 / 255.0, alpha: 0.84)
        tf.focusRingType = .none
        tf.wantsLayer = true
        tf.layer?.cornerRadius = 7
        tf.layer?.borderWidth = 1.5
        tf.layer?.borderColor = Self.liquidBlueCG(alpha: 1.0)
        tf.delegate = self

        addSubview(tf)
        inlineTextField = tf
        resizeInlineTextFieldToFit()
        window?.makeFirstResponder(tf)
        refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
    }

    private func resizeInlineTextFieldToFit() {
        guard let tf = inlineTextField,
              let sel = selectionRect?.standardized,
              let anchor = editingTextAnchorSelectionLocal else { return }
        let maxW = max(100.0, CGFloat(sel.width - anchor.x) - 6.0)
        let sample = tf.stringValue.isEmpty ? (tf.placeholderString ?? " ") : tf.stringValue
        let measured = AnnotationCanvasRenderer.measureTextSize(
            text: sample,
            fontSize: editingTextFontSize,
            filled: editingTextFilled,
            maxWidth: maxW
        )
        let viewX = CGFloat(sel.x + anchor.x)
        let viewY = CGFloat(sel.y + anchor.y)
        let fieldW = max(100.0, min(maxW, ceil(measured.width) + 12.0))
        let fieldH = max(28.0, min(CGFloat(sel.maxY) - viewY - 4.0, ceil(measured.height) + 8.0))
        tf.frame = NSRect(x: viewX, y: viewY, width: fieldW, height: max(28.0, fieldH))
    }

    private func syncActiveTextEditorStyle(
        color: RGBA8Color? = nil,
        fontSize: Double? = nil,
        filled: Bool? = nil
    ) {
        guard let tf = inlineTextField else { return }
        if let color {
            editingTextColor = color
            tf.textColor = AnnotationCanvasRenderer.nsColor(from: color)
        }
        if let fontSize {
            editingTextFontSize = fontSize
            tf.font = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: .semibold)
        }
        if let filled {
            editingTextFilled = filled
        }
        resizeInlineTextFieldToFit()
    }

    private func commitInlineTextIfNeeded() {
        guard let tf = inlineTextField else { return }
        let rawText = tf.currentEditor()?.string ?? tf.stringValue
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let anchor = editingTextAnchorSelectionLocal ?? Point2D(x: 12, y: 12)
        let editID = editingTextElementID
        let commitColor = editingTextColor
        let commitFontSize = editingTextFontSize
        let commitFilled = editingTextFilled
        let maxW = max(100.0, CGFloat((selectionRect?.standardized.width ?? 320.0) - anchor.x) - 6.0)
        removeInlineTextField()

        if let editID {
            if trimmed.isEmpty {
                document.remove(id: editID)
            } else if var existing = document.element(id: editID) {
                let measured = AnnotationCanvasRenderer.measureTextSize(
                    text: trimmed,
                    fontSize: commitFontSize,
                    filled: commitFilled,
                    maxWidth: maxW
                )
                existing.text = trimmed
                existing.color = commitColor
                existing.fontSize = commitFontSize
                existing.filled = commitFilled
                existing.rect = Rect2D(
                    x: anchor.x,
                    y: anchor.y,
                    width: Double(measured.width),
                    height: Double(measured.height)
                )
                document.update(existing)
            }
        } else if !trimmed.isEmpty {
            let measured = AnnotationCanvasRenderer.measureTextSize(
                text: trimmed,
                fontSize: commitFontSize,
                filled: commitFilled,
                maxWidth: maxW
            )
            let box = Rect2D(
                x: anchor.x,
                y: anchor.y,
                width: Double(measured.width),
                height: Double(measured.height)
            )
            let element = AnnotationElement(
                kind: .text,
                rect: box,
                color: commitColor,
                strokeWidth: activeStrokeWidth,
                fontSize: commitFontSize,
                text: trimmed,
                filled: commitFilled
            )
            document.add(element)
        }
        floatingToolbar?.refreshState()
        window?.invalidateCursorRects(for: self)
        refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
    }

    private func removeInlineTextField() {
        let hadTextFocus: Bool = {
            guard let tf = inlineTextField, let fr = window?.firstResponder else { return false }
            return fr === tf || fr === tf.currentEditor()
        }()
        inlineTextField?.delegate = nil
        inlineTextField?.removeFromSuperview()
        inlineTextField = nil
        editingTextElementID = nil
        editingTextAnchorSelectionLocal = nil
        if hadTextFocus || window?.firstResponder === window {
            window?.makeFirstResponder(self)
        }
        refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
    }

    func controlTextDidChange(_ obj: Notification) {
        resizeInlineTextFieldToFit()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // Strict IME safety: NEVER intercept Return / Escape / Arrows while composing CJK marked text.
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let mods = NSApp.currentEvent?.modifierFlags.intersection(Self.relevantModifiers) ?? []
            if mods.contains(.shift) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                resizeInlineTextFieldToFit()
                return true
            }
            commitInlineTextIfNeeded()
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            removeInlineTextField()
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    // MARK: - Annotation Interaction & Toolbar Callbacks

    private func beginAnnotationInteraction(atSelectionLocal pt: Point2D, modifiers: NSEvent.ModifierFlags) {
        switch activeTool {
        case .select:
            break
        case .stepCounter:
            let step = document.nextStepCounterElement(at: pt, color: activeColor, fontSize: activeFontSize)
            document.add(step)
            floatingToolbar?.refreshState()
            window?.invalidateCursorRects(for: self)
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
        case .text:
            beginInlineTextEditor(existingElement: nil, selectionLocalAnchor: pt)
        case .ruler:
            if let sel = selectionRect?.standardized {
                let displayPt = Point2D(x: sel.x + pt.x, y: sel.y + pt.y)
                if let measurement = activeRulerMeasurement ?? measureRuler(at: displayPt) {
                    stampRulerMeasurement(measurement, intoSelection: sel, stampBothAxes: modifiers.contains(.shift))
                }
            }
        case .freehand, .highlighter:
            dragMode = .drawingAnnotation(anchor: pt)
            draftAnnotation = AnnotationElement(
                kind: activeTool,
                points: [pt],
                color: activeColor,
                strokeWidth: activeStrokeWidth,
                intensity: activeIntensity
            )
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
        case .line, .arrow:
            dragMode = .drawingAnnotation(anchor: pt)
            draftAnnotation = AnnotationElement(
                kind: activeTool,
                startPoint: pt,
                endPoint: pt,
                color: activeColor,
                strokeWidth: activeStrokeWidth
            )
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
        case .rectangle, .ellipse, .mosaic, .gaussianBlur, .spotlight, .smartErase, .curtain:
            dragMode = .drawingAnnotation(anchor: pt)
            draftAnnotation = AnnotationElement(
                kind: activeTool,
                rect: Rect2D(x: pt.x, y: pt.y, width: 0, height: 0),
                color: activeColor,
                strokeWidth: activeStrokeWidth,
                filled: activeFilled,
                intensity: activeIntensity,
                isHorizontal: true
            )
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
        }
    }

    private func stampRulerMeasurement(
        _ measurement: PixelRulerMeasurement,
        intoSelection sel: Rect2D,
        stampBothAxes: Bool
    ) {
        func translate(_ el: AnnotationElement) -> AnnotationElement {
            var copy = el
            copy.startPoint = Point2D(x: el.startPoint.x - sel.x, y: el.startPoint.y - sel.y)
            copy.endPoint = Point2D(x: el.endPoint.x - sel.x, y: el.endPoint.y - sel.y)
            return copy
        }

        let hAnn = translate(measurement.makeHorizontalRulerAnnotation(color: activeColor, strokeWidth: 1.5, fontSize: 11))
        document.add(hAnn)
        if stampBothAxes || measurement.verticalSpanPx < Int(Double(bounds.height) * descriptor.scaleFactor) {
            let vAnn = translate(measurement.makeVerticalRulerAnnotation(color: activeColor, strokeWidth: 1.5, fontSize: 11))
            document.add(vAnn)
        }
        floatingToolbar?.refreshState()
        window?.invalidateCursorRects(for: self)
        refreshOverlayDisplay(chromeDirtyRect: chromeDirtyRect(for: sel))
    }

    private func selectAnnotationTool(_ kind: AnnotationToolKind) {
        commitInlineTextIfNeeded()
        activeTool = kind
        if kind != .select {
            document.selectedID = nil
        }
        isRulerToggleActive = (kind == .ruler)
        if !isPixelRulerEffective {
            activeRulerMeasurement = nil
        }
        showOrRepositionToolbar(preserveAnchor: true)
        window?.invalidateCursorRects(for: self)
        refreshOverlayDisplay()
    }

    func prewarmFloatingToolbarIfNeeded() {
        guard floatingToolbar == nil else { return }
        let tb = ensureFloatingToolbar()
        tb.isHidden = true
    }

    private func ensureFloatingToolbar() -> OverlayFloatingToolbar {
        if let existing = floatingToolbar {
            return existing
        }
        let tb = OverlayFloatingToolbar(mode: mode, languageOverride: languageOverride)
        tb.onSelectTool = { [weak self] kind in
            self?.selectAnnotationTool(kind)
        }
        tb.onSelectColor = { [weak self] color in
            guard let self else { return }
            self.activeColor = color
            self.controller?.lastUsedColor = color
            self.syncActiveTextEditorStyle(color: color)
            if let id = self.document.selectedID, self.document.setColor(id: id, color: color) {
                self.rebuildSelectionEffectCache()
            }
            self.floatingToolbar?.refreshState()
            self.refreshOverlayDisplay(chromeDirtyRect: self.selectionRect.map(self.chromeDirtyRect(for:)))
        }
        tb.onAdjustSize = { [weak self] delta in
            self?.adjustActiveSize(delta: delta)
        }
        tb.onToggleFilled = { [weak self] in
            guard let self else { return }
            self.activeFilled.toggle()
            self.controller?.lastUsedFilled = self.activeFilled
            self.syncActiveTextEditorStyle(filled: self.activeFilled)
            if var selEl = self.document.selectedElement,
               (selEl.kind == .rectangle || selEl.kind == .ellipse || selEl.kind == .text) {
                selEl.filled = self.activeFilled
                self.document.update(selEl)
            }
            self.floatingToolbar?.refreshState()
            self.refreshOverlayDisplay(chromeDirtyRect: self.selectionRect.map(self.chromeDirtyRect(for:)))
        }
        tb.onChangeIntensity = { [weak self] intensity, isDragging in
            guard let self else { return }
            let clamped = min(0.95, max(0.1, intensity))
            self.activeIntensity = clamped
            self.controller?.lastUsedIntensity = clamped
            if let id = self.document.selectedID,
               let el = self.document.element(id: id),
               (AnnotationCanvasRenderer.isPixelMutatingKind(el.kind) || el.kind == .spotlight) {
                if isDragging {
                    self.intensityPreviewTask?.cancel()
                    self.intensityPreviewTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 16_000_000)
                        guard let self, !Task.isCancelled else { return }
                        self.rebuildSelectionEffectCache(intensityOverride: (id: id, intensity: clamped))
                        self.refreshOverlayDisplay(redrawChrome: false)
                    }
                } else {
                    self.intensityPreviewTask?.cancel()
                    self.intensityPreviewTask = nil
                    _ = self.document.setIntensity(id: id, intensity: clamped)
                    self.rebuildSelectionEffectCache()
                    self.floatingToolbar?.refreshState()
                    self.refreshOverlayDisplay(redrawChrome: false)
                }
            }
        }
        tb.onToggleDownscale1x = { [weak self] in
            guard let self, let ctrl = self.controller else { return }
            ctrl.downscaleTo1x.toggle()
            self.floatingToolbar?.refreshState()
            self.refreshOverlayDisplay(chromeDirtyRect: self.selectionRect.map(self.chromeDirtyRect(for:)))
        }
        tb.onToggleWindowShadow = { [weak self] in
            guard let self, let ctrl = self.controller else { return }
            ctrl.includeWindowShadowOverride.toggle()
            self.floatingToolbar?.refreshState()
            self.refreshOverlayDisplay(chromeDirtyRect: self.selectionRect.map(self.chromeDirtyRect(for:)))
        }
        tb.onUndo = { [weak self] in self?.performUndo() }
        tb.onRedo = { [weak self] in self?.performRedo() }
        tb.onAction = { [weak self] action in self?.triggerAction(action) }
        tb.onCancel = { [weak self] in self?.controller?.handleCancel() }
        tb.stateProvider = { [weak self] in
            guard let self else {
                return OverlayFloatingToolbar.State()
            }
            return OverlayFloatingToolbar.State(
                activeTool: self.activeTool,
                activeColor: self.activeColor,
                strokeWidth: self.activeStrokeWidth,
                fontSize: self.activeFontSize,
                filled: self.activeFilled,
                intensity: self.activeIntensity,
                downscaleTo1x: self.controller?.downscaleTo1x ?? false,
                showShadowToggle: self.isUnclippedSingleWindowSelected,
                includeWindowShadow: self.controller?.includeWindowShadowOverride ?? false,
                canUndo: self.document.canUndo,
                canRedo: self.document.canRedo
            )
        }
        tb.isHidden = true
        addSubview(tb)
        floatingToolbar = tb
        return tb
    }

    private func showOrRepositionToolbar(preserveAnchor: Bool = false) {
        guard let sel = selectionRect?.standardized, !sel.isEmpty else {
            floatingToolbar?.isHidden = true
            window?.invalidateCursorRects(for: self)
            return
        }

        let tb = ensureFloatingToolbar()
        let wasHidden = tb.isHidden
        let oldFrame = tb.frame

        tb.refreshState()

        let margin: CGFloat = 10
        let maxAvailW = max(220, bounds.width - margin * 2)
        let expandedSize = tb.expandedPreferredSize

        // Decide anchor edge once per selection geometry (reserving room for secondaryRow so toolbar never flips mid-edit).
        if !preserveAnchor || wasHidden {
            if CGFloat(sel.maxY) + margin + expandedSize.height + margin <= bounds.height {
                toolbarPlacement = .below
            } else if CGFloat(sel.minY) - margin - expandedSize.height >= margin {
                toolbarPlacement = .above
            } else {
                toolbarPlacement = .insideBottom
            }
        }

        // When placed above or pinned to screen bottom, place secondaryRow ABOVE primaryRow
        // so expanding/collapsing style options grows upward while keeping primaryRow locked under the cursor!
        tb.setSecondaryRowAbovePrimary(toolbarPlacement != .below)

        let rawSize = tb.preferredSize
        let tbSize = NSSize(width: min(rawSize.width, maxAvailW), height: rawSize.height)

        var tx: CGFloat
        if preserveAnchor && !wasHidden && oldFrame.width > 1 {
            tx = oldFrame.minX
        } else {
            tx = CGFloat(sel.maxX) - tbSize.width
            if tx < margin {
                tx = CGFloat(sel.minX)
            }
        }
        tx = max(margin, min(bounds.width - tbSize.width - margin, tx))

        var ty: CGFloat
        if preserveAnchor && !wasHidden && oldFrame.height > 1 {
            switch toolbarPlacement {
            case .below:
                ty = oldFrame.minY
            case .above, .insideBottom:
                ty = oldFrame.maxY - tbSize.height
            }
        } else {
            switch toolbarPlacement {
            case .below:
                ty = CGFloat(sel.maxY) + margin
            case .above:
                ty = CGFloat(sel.minY) - tbSize.height - margin
            case .insideBottom:
                ty = bounds.height - tbSize.height - margin
            }
        }
        ty = max(margin, min(bounds.height - tbSize.height - margin, ty))

        // Resize frame FIRST, then lay out subviews to prevent Auto Layout constraint fights.
        tb.frame = NSRect(x: tx.rounded(), y: ty.rounded(), width: tbSize.width, height: tbSize.height)
        tb.layoutSubtreeIfNeeded()
        tb.isHidden = false
        window?.invalidateCursorRects(for: self)
    }

    private func performUndo() {
        commitInlineTextIfNeeded()
        if document.undo() {
            rebuildSelectionEffectCache()
            floatingToolbar?.refreshState()
            window?.invalidateCursorRects(for: self)
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
        }
    }

    private func performRedo() {
        commitInlineTextIfNeeded()
        if document.redo() {
            rebuildSelectionEffectCache()
            floatingToolbar?.refreshState()
            window?.invalidateCursorRects(for: self)
            refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
        }
    }

    private func adjustActiveSize(delta: Double) {
        let editingText = (inlineTextField != nil)
        if editingText || activeTool == .text || activeTool == .stepCounter {
            let base = editingText ? editingTextFontSize : activeFontSize
            activeFontSize = min(96.0, max(10.0, base + delta * 2.0))
            controller?.lastUsedFontSize = activeFontSize
            syncActiveTextEditorStyle(fontSize: activeFontSize)
            if let id = document.selectedID, !editingText {
                document.setFontSize(id: id, size: activeFontSize)
            }
        } else {
            activeStrokeWidth = min(32.0, max(1.0, activeStrokeWidth + delta))
            controller?.lastUsedStrokeWidth = activeStrokeWidth
            if let id = document.selectedID {
                document.setStrokeWidth(id: id, width: activeStrokeWidth)
            }
        }
        floatingToolbar?.refreshState()
        window?.invalidateCursorRects(for: self)
        refreshOverlayDisplay(chromeDirtyRect: selectionRect.map(chromeDirtyRect(for:)))
    }

    private func triggerAction(_ action: OverlayCompletionAction) {
        commitInlineTextIfNeeded()

        if let sel = selectionRect?.standardized, sel.width >= 2, sel.height >= 2 {
            controller?.completeSelection(
                from: self,
                descriptor: descriptor,
                localRect: sel,
                annotations: document.elements,
                singleWindow: selectedSingleWindow,
                multiWindowIDs: [],
                historyImage: historyOverrideImage,
                historyScale: historyOverrideScale,
                action: action
            )
            return
        }

        if let controller, !controller.selectedWindowIDs.isEmpty,
           let multiUnion = controller.multiWindowUnionLocalRect(for: descriptor) {
            let singleFallback = controller.selectedWindowIDs.count == 1
                ? controller.windowCandidate(id: controller.selectedWindowIDs[0])
                : nil
            controller.completeSelection(
                from: self,
                descriptor: descriptor,
                localRect: multiUnion,
                annotations: document.elements,
                singleWindow: singleFallback,
                multiWindowIDs: controller.selectedWindowIDs,
                historyImage: nil,
                historyScale: nil,
                action: action
            )
        }
    }

    // MARK: - Multi-Window & Selection Effect Cache Helpers

    private func multiWindowHintText() -> String? {
        guard selectionRect == nil, let count = controller?.selectedWindowIDs.count, count > 0 else { return nil }
        return L10n.format("overlay.multi_window.selected_hint", languageOverride: languageOverride, count)
    }

    private func rebuildSelectionEffectCache(
        intensityOverride: (id: UUID, intensity: Double)? = nil
    ) {
        guard let sel = selectionRect?.standardized, !sel.isEmpty else {
            cachedSelectionBaseCrop = nil
            cachedSelectionBaseCropRect = nil
            cachedSelectionEffectImage = nil
            return
        }
        var effectElements = document.elements.filter {
            AnnotationCanvasRenderer.isPixelMutatingKind($0.kind) || $0.kind == .spotlight
        }
        guard !effectElements.isEmpty else {
            cachedSelectionEffectImage = nil
            return
        }
        if let override = intensityOverride,
           let idx = effectElements.firstIndex(where: { $0.id == override.id }) {
            effectElements[idx].intensity = override.intensity
        }

        if let histImg = historyOverrideImage {
            cachedSelectionEffectImage = AnnotationCanvasRenderer.render(
                baseImage: histImg,
                logicalSize: CGSize(width: sel.width, height: sel.height),
                captureScale: historyOverrideScale ?? descriptor.scaleFactor,
                elements: effectElements,
                backdrop: nil,
                downscaleTo1x: false
            )
            return
        }

        guard let bg = displayImage else {
            cachedSelectionBaseCrop = nil
            cachedSelectionBaseCropRect = nil
            cachedSelectionEffectImage = nil
            return
        }
        let scaleX = Double(bg.width) / max(1.0, Double(bounds.width))
        let scaleY = Double(bg.height) / max(1.0, Double(bounds.height))
        let pxRect = PixelRect(
            x: Int((sel.x * scaleX).rounded(.down)),
            y: Int((sel.y * scaleY).rounded(.down)),
            width: max(1, Int((sel.width * scaleX).rounded(.up))),
            height: max(1, Int((sel.height * scaleY).rounded(.up))),
            displayID: descriptor.id,
            scaleFactor: descriptor.scaleFactor
        )

        // Reuse cached selection base crop across repeated mosaic/blur/spotlight intensity edits!
        let baseCrop: CGImage
        if let existing = cachedSelectionBaseCrop, cachedSelectionBaseCropRect == pxRect {
            baseCrop = existing
        } else {
            guard let freshlyCropped = AnnotationCanvasRenderer.crop(image: bg, pixelRect: pxRect) else {
                cachedSelectionBaseCrop = nil
                cachedSelectionBaseCropRect = nil
                cachedSelectionEffectImage = nil
                return
            }
            cachedSelectionBaseCrop = freshlyCropped
            cachedSelectionBaseCropRect = pxRect
            baseCrop = freshlyCropped
        }

        cachedSelectionEffectImage = AnnotationCanvasRenderer.render(
            baseImage: baseCrop,
            logicalSize: CGSize(width: sel.width, height: sel.height),
            captureScale: descriptor.scaleFactor,
            elements: effectElements,
            backdrop: nil,
            downscaleTo1x: false
        )
    }

    // MARK: - Zero-Alloc GPU Magnifier Sampling & Direct-Pointer 5K Pixel Ruler

    private func ensureDirectPixelView() -> DirectPixelView? {
        if let existing = directPixelView {
            return existing
        }
        guard !directPixelViewAttempted, let img = displayImage else {
            return nil
        }
        directPixelViewAttempted = true
        let view = DirectPixelView(image: img)
        directPixelView = view
        return view
    }

    private func ensureSinglePixelContext() -> CGContext? {
        if let existing = singlePixelContext {
            return existing
        }
        let ctx = CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: Self.sRGBSpace,
            bitmapInfo: Self.nativeBGRABitmapInfo
        )
        singlePixelContext = ctx
        return ctx
    }

    private func sampleSinglePixelSRGB(from image: CGImage, x: Int, y: Int) -> RGBA8Color? {
        guard let cropped = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let ctx = ensureSinglePixelContext(),
              let dataPtr = ctx.data else {
            return nil
        }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = dataPtr.assumingMemoryBound(to: UInt8.self)
        // Native BGRA little-endian byte order: [0:B, 1:G, 2:R, 3:A]
        return RGBA8Color(r: bytes[2], g: bytes[1], b: bytes[0], a: bytes[3])
    }

    private func updateMagnifierSample(at localPt: Point2D) {
        guard let img = displayImage, bounds.width > 0, bounds.height > 0 else { return }
        let scaleX = Double(img.width) / Double(bounds.width)
        let scaleY = Double(img.height) / Double(bounds.height)
        let cx = max(0, min(img.width - 1, Int((localPt.x * scaleX).rounded(.down))))
        let cy = max(0, min(img.height - 1, Int((localPt.y * scaleY).rounded(.down))))

        // Deduplicate sub-pixel cursor movements onto the same physical pixel.
        if let last = lastMagnifierPixel, last.x == cx, last.y == cy {
            return
        }
        lastMagnifierPixel = (cx, cy)
        magnifierPixelCoord = (cx, cy)

        // O(1) direct byte read on sRGB displays; 1×1 ColorSync sRGB conversion on wide-gamut (Display P3 / HDR)
        // displays so HEX/RGB readouts remain 100% ColorSync-accurate without allocating a 15×11 CGImage patch.
        if img.colorSpace?.name == CGColorSpace.sRGB,
           let pxView = ensureDirectPixelView(),
           pxView.isSRGBDirectSafe {
            magnifierCenterColor = pxView.readRGBA(atX: cx, y: cy)
        } else if let sampled = sampleSinglePixelSRGB(from: img, x: cx, y: cy) {
            magnifierCenterColor = sampled
        }
    }

    private func measureRuler(at localPt: Point2D) -> PixelRulerMeasurement? {
        guard let img = displayImage, bounds.width > 0, bounds.height > 0 else { return nil }
        let scaleX = Double(img.width) / Double(bounds.width)
        let scaleY = Double(img.height) / Double(bounds.height)
        let px = max(0, min(img.width - 1, Int((localPt.x * scaleX).rounded())))
        let py = max(0, min(img.height - 1, Int((localPt.y * scaleY).rounded())))

        if let pxView = ensureDirectPixelView(), pxView.isValid4Channel8Bit {
            return withExtendedLifetime(pxView.cfData) {
                PixelRulerEngine.measureDirect4Channel(
                    baseAddress: pxView.baseAddress,
                    width: pxView.width,
                    height: pxView.height,
                    bytesPerRow: pxView.bytesPerRow,
                    atX: px,
                    y: py,
                    scaleFactor: descriptor.scaleFactor
                )
            }
        }
        return AnnotationCanvasRenderer.measureRulerCross(
            in: img,
            atX: px,
            y: py,
            scaleFactor: descriptor.scaleFactor
        )
    }

    private func updateRulerMeasurement(at localPt: Point2D) {
        activeRulerMeasurement = measureRuler(at: localPt)
    }

    private func nudgeRulerProbe(direction: NudgeDirection, pixels: Int) {
        let basePt = rulerProbePoint ?? cursorLocalPoint ?? Point2D(x: Double(bounds.midX), y: Double(bounds.midY))
        let step = Double(pixels) / descriptor.scaleFactor
        var next = basePt
        switch direction {
        case .left: next.x -= step
        case .right: next.x += step
        case .up: next.y -= step
        case .down: next.y += step
        }
        next.x = max(0, min(Double(bounds.width), next.x))
        next.y = max(0, min(Double(bounds.height), next.y))
        rulerProbePoint = next
        cursorLocalPoint = next
        updateMagnifierSample(at: next)
        updateRulerMeasurement(at: next)
        refreshOverlayDisplay()
    }

    private func showFlashBadge(_ text: String) {
        flashBadgeTask?.cancel()
        flashBadgeText = text
        refreshOverlayDisplay()
        flashBadgeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard let self, !Task.isCancelled else { return }
            self.flashBadgeText = nil
            self.refreshOverlayDisplay()
        }
    }

    // MARK: - Geometry & Handle Helpers

    private func localPoint(from event: NSEvent) -> Point2D {
        let p = convert(event.locationInWindow, from: nil)
        return Point2D(x: Double(p.x), y: Double(p.y))
    }

    private func clampedLocalPoint(from event: NSEvent) -> Point2D {
        let p = localPoint(from: event)
        return Point2D(
            x: max(0.0, min(Double(bounds.width), p.x)),
            y: max(0.0, min(Double(bounds.height), p.y))
        )
    }

    private func clampPoint(_ pt: Point2D, to rect: Rect2D) -> Point2D {
        Point2D(
            x: max(0.0, min(rect.width, pt.x)),
            y: max(0.0, min(rect.height, pt.y))
        )
    }

    private func snappedLineEnd(from start: Point2D, to end: Point2D) -> Point2D {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        guard dist > 0.5 else { return end }
        let angle = atan2(dy, dx)
        let step = Double.pi / 4.0
        let snapped = (angle / step).rounded() * step
        return Point2D(x: start.x + cos(snapped) * dist, y: start.y + sin(snapped) * dist)
    }

    private func selectionHandlePoint(_ handle: SelectionHandle, in rect: Rect2D) -> Point2D {
        switch handle {
        case .topLeft: return Point2D(x: rect.minX, y: rect.minY)
        case .top: return Point2D(x: rect.midX, y: rect.minY)
        case .topRight: return Point2D(x: rect.maxX, y: rect.minY)
        case .right: return Point2D(x: rect.maxX, y: rect.midY)
        case .bottomRight: return Point2D(x: rect.maxX, y: rect.maxY)
        case .bottom: return Point2D(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return Point2D(x: rect.minX, y: rect.maxY)
        case .left: return Point2D(x: rect.minX, y: rect.midY)
        }
    }

    private func hitTestSelectionHandle(at pt: Point2D, in rect: Rect2D, tolerance: Double = 8.5) -> SelectionHandle? {
        for handle in SelectionHandle.allCases {
            if pt.distance(to: selectionHandlePoint(handle, in: rect)) <= tolerance {
                return handle
            }
        }
        return nil
    }

    private func resizeSelectionRect(_ original: Rect2D, handle: SelectionHandle, to pt: Point2D, bounds: Rect2D) -> Rect2D {
        var x1 = original.minX
        var y1 = original.minY
        var x2 = original.maxX
        var y2 = original.maxY

        switch handle {
        case .topLeft:
            x1 = pt.x
            y1 = pt.y
        case .top:
            y1 = pt.y
        case .topRight:
            x2 = pt.x
            y1 = pt.y
        case .right:
            x2 = pt.x
        case .bottomRight:
            x2 = pt.x
            y2 = pt.y
        case .bottom:
            y2 = pt.y
        case .bottomLeft:
            x1 = pt.x
            y2 = pt.y
        case .left:
            x1 = pt.x
        }

        let raw = Rect2D(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1))
        return SelectionSnapper.snapToPixelGrid(raw, scaleFactor: descriptor.scaleFactor).intersection(bounds)
    }

    private func annotationHandlePoints(for element: AnnotationElement) -> [(ResizeHandle, Point2D)] {
        switch element.kind {
        case .line, .arrow, .ruler:
            return [(.start, element.startPoint), (.end, element.endPoint)]
        case .stepCounter:
            let radius = max(12.0, element.fontSize * 0.875)
            return [(.bottomRight, Point2D(x: element.startPoint.x + radius, y: element.startPoint.y))]
        default:
            let b = element.boundingBox
            return [
                (.topLeft, Point2D(x: b.minX, y: b.minY)),
                (.topRight, Point2D(x: b.maxX, y: b.minY)),
                (.bottomLeft, Point2D(x: b.minX, y: b.maxY)),
                (.bottomRight, Point2D(x: b.maxX, y: b.maxY))
            ]
        }
    }

    private func hitTestAnnotationHandle(for element: AnnotationElement, at pt: Point2D) -> ResizeHandle? {
        for (handle, hPt) in annotationHandlePoints(for: element) {
            if pt.distance(to: hPt) <= 8.5 {
                return handle
            }
        }
        return nil
    }

    private func nudgeDirection(for event: NSEvent, mods: NSEvent.ModifierFlags) -> NudgeDirection? {
        switch event.keyCode {
        case 123: return .left
        case 124: return .right
        case 126: return .up
        case 125: return .down
        default:
            break
        }
        // WASD support when no Command/Option/Control is held.
        if mods.isEmpty || mods == .shift {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "a": return .left
            case "d": return .right
            case "w": return .up
            case "s": return .down
            default: return nil
            }
        }
        return nil
    }
}

// MARK: - iOS 27 Liquid Glass Floating In-Place Annotation Toolbar

@MainActor
private final class OverlayFloatingToolbar: NSView {
    struct State {
        var activeTool: AnnotationToolKind = .select
        var activeColor: RGBA8Color = RGBA8Color(hex: 0xFF3B30)
        var strokeWidth: Double = 3.0
        var fontSize: Double = 16.0
        var filled: Bool = false
        var intensity: Double = 0.65
        var downscaleTo1x: Bool = false
        var showShadowToggle: Bool = false
        var includeWindowShadow: Bool = false
        var canUndo: Bool = false
        var canRedo: Bool = false
    }

    var stateProvider: (() -> State)?
    var onSelectTool: ((AnnotationToolKind) -> Void)?
    var onSelectColor: ((RGBA8Color) -> Void)?
    var onAdjustSize: ((Double) -> Void)?
    var onToggleFilled: (() -> Void)?
    var onChangeIntensity: ((Double, Bool) -> Void)?
    var onToggleDownscale1x: (() -> Void)?
    var onToggleWindowShadow: (() -> Void)?
    var onUndo: (() -> Void)?
    var onRedo: (() -> Void)?
    var onAction: ((OverlayCompletionAction) -> Void)?
    var onCancel: (() -> Void)?

    private let mode: OverlayMode
    private let languageOverride: String?

    var toolbarMode: OverlayMode { mode }
    var toolbarLanguageOverride: String? { languageOverride }

    private let glassView = NSVisualEffectView()
    private let frostTintView = NSView()
    private let topSpecularLine = NSView()
    private let rowDividerLine = NSView()

    private let outerStack = NSStackView()
    private let primaryRow = NSStackView()
    private let secondaryRow = NSStackView()
    private var isSecondaryAbovePrimary: Bool = false

    private var toolButtons: [AnnotationToolKind: OverlayToolbarButton] = [:]
    private var colorButtons: [(RGBA8Color, OverlayToolbarButton)] = []
    private var sizeLabel: NSTextField?
    private var filledButton: OverlayToolbarButton?
    private var intensitySlider: NSSlider?
    private var intensityBox: NSView?
    private var downscaleButton: OverlayToolbarButton?
    private var shadowToggleButton: OverlayToolbarButton?
    private var undoButton: OverlayToolbarButton?
    private var redoButton: OverlayToolbarButton?

    private static let swatches: [RGBA8Color] = [
        RGBA8Color(hex: 0xFF3B30), // iOS Red
        RGBA8Color(hex: 0x007AFF), // Apple Blue
        RGBA8Color(hex: 0xFF9500), // Amber
        RGBA8Color(hex: 0x34C759), // Emerald
        RGBA8Color(hex: 0x5856D6), // Indigo
        RGBA8Color(hex: 0xFF2D55), // Pink
        .white,                    // Pure White
        RGBA8Color(hex: 0x1C1C1E)  // Graphite
    ]

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    var preferredSize: NSSize {
        primaryRow.layoutSubtreeIfNeeded()
        let pSize = primaryRow.fittingSize
        var contentW = pSize.width
        var contentH = max(25.0, pSize.height)

        if mode != .scrollRegionSelection && !secondaryRow.isHidden {
            secondaryRow.layoutSubtreeIfNeeded()
            let sSize = secondaryRow.fittingSize
            contentW = max(contentW, sSize.width)
            contentH += 8.0 + max(24.0, sSize.height)
        }
        return NSSize(
            width: max(220, ceil(contentW) + 16.0),
            height: ceil(contentH) + 12.0
        )
    }

    var expandedPreferredSize: NSSize {
        primaryRow.layoutSubtreeIfNeeded()
        let pSize = primaryRow.fittingSize
        var contentW = pSize.width
        var contentH = max(25.0, pSize.height)

        if mode != .scrollRegionSelection {
            secondaryRow.layoutSubtreeIfNeeded()
            let sSize = secondaryRow.fittingSize
            contentW = max(contentW, sSize.width)
            contentH += 8.0 + max(24.0, sSize.height)
        }
        return NSSize(
            width: max(220, ceil(contentW) + 16.0),
            height: ceil(contentH) + 12.0
        )
    }

    init(mode: OverlayMode, languageOverride: String?) {
        self.mode = mode
        self.languageOverride = languageOverride
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.cornerRadius = 14
        shadow = NSShadow()
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.38
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 0, height: -5)

        glassView.frame = bounds
        glassView.autoresizingMask = [.width, .height]
        glassView.material = .hudWindow
        glassView.blendingMode = .withinWindow
        glassView.state = .active
        glassView.wantsLayer = true
        glassView.layer?.cornerRadius = 14
        glassView.layer?.masksToBounds = true
        glassView.layer?.borderWidth = 1.0
        glassView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor

        frostTintView.frame = bounds
        frostTintView.autoresizingMask = [.width, .height]
        frostTintView.wantsLayer = true
        frostTintView.layer?.backgroundColor = NSColor(srgbRed: 22.0 / 255.0, green: 24.0 / 255.0, blue: 30.0 / 255.0, alpha: 0.34).cgColor
        glassView.addSubview(frostTintView)
        addSubview(glassView)

        topSpecularLine.wantsLayer = true
        topSpecularLine.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        addSubview(topSpecularLine)

        rowDividerLine.wantsLayer = true
        rowDividerLine.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        rowDividerLine.isHidden = true
        addSubview(rowDividerLine)

        buildRows()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        glassView.frame = bounds
        frostTintView.frame = glassView.bounds
        topSpecularLine.frame = NSRect(x: 14, y: 1, width: max(0, bounds.width - 28), height: 1)

        if mode != .scrollRegionSelection && !secondaryRow.isHidden {
            let pFrame = outerStack.convert(primaryRow.frame, to: self)
            let sFrame = outerStack.convert(secondaryRow.frame, to: self)
            let midY = isSecondaryAbovePrimary
                ? (sFrame.maxY + pFrame.minY) * 0.5
                : (pFrame.maxY + sFrame.minY) * 0.5
            rowDividerLine.isHidden = false
            rowDividerLine.frame = NSRect(x: 10, y: midY.rounded(), width: max(0, bounds.width - 20), height: 1)
        } else {
            rowDividerLine.isHidden = true
        }
    }

    func setSecondaryRowAbovePrimary(_ above: Bool) {
        guard mode != .scrollRegionSelection, isSecondaryAbovePrimary != above else { return }
        isSecondaryAbovePrimary = above
        outerStack.removeArrangedSubview(primaryRow)
        outerStack.removeArrangedSubview(secondaryRow)
        primaryRow.removeFromSuperview()
        secondaryRow.removeFromSuperview()
        if above {
            outerStack.addArrangedSubview(secondaryRow)
            outerStack.addArrangedSubview(primaryRow)
        } else {
            outerStack.addArrangedSubview(primaryRow)
            outerStack.addArrangedSubview(secondaryRow)
        }
    }

    // Consume all pointer/scroll events on toolbar chrome so clicking a 1px gap NEVER leaks to OverlayDisplayView.
    override func mouseDown(with event: NSEvent) {
        if !(window?.firstResponder is NSTextView), let overlayView = superview {
            window?.makeFirstResponder(overlayView)
        }
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {}

    override func rightMouseDown(with event: NSEvent) {
        if !(window?.firstResponder is NSTextView), let overlayView = superview {
            window?.makeFirstResponder(overlayView)
        }
    }

    override func scrollWheel(with event: NSEvent) {}

    private func tr(_ key: String) -> String {
        L10n.tr(key, languageOverride: languageOverride)
    }

    private func buildRows() {
        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 8
        outerStack.translatesAutoresizingMaskIntoConstraints = false

        primaryRow.orientation = .horizontal
        primaryRow.alignment = .centerY
        primaryRow.spacing = 2

        secondaryRow.orientation = .horizontal
        secondaryRow.alignment = .centerY
        secondaryRow.spacing = 6

        if mode == .scrollRegionSelection {
            let startTitle = tr("scroll.title")
            let startBtn = makeActionPill(
                title: startTitle,
                tooltip: "\(startTitle) (Enter)",
                accent: true,
                action: #selector(handleStartScroll)
            )
            let cancelBtn = makeIconBtn("xmark", tooltip: "\(tr("common.cancel")) (Esc)", style: .destructive, action: #selector(handleCancelClick))
            primaryRow.addArrangedSubview(startBtn)
            primaryRow.addArrangedSubview(cancelBtn)
            outerStack.addArrangedSubview(primaryRow)
        } else {
            let tools: [(AnnotationToolKind, String, String)] = [
                (.select, "cursorarrow", "\(tr("tool.select")) (V)"),
                (.rectangle, "rectangle", "\(tr("tool.rect")) (1)"),
                (.ellipse, "circle", "\(tr("tool.ellipse")) (2)"),
                (.line, "line.diagonal", "\(tr("tool.line")) (3)"),
                (.arrow, "arrow.up.right", "\(tr("tool.arrow")) (4)"),
                (.freehand, "pencil.tip", "\(tr("tool.freehand")) (5)"),
                (.highlighter, "highlighter", "\(tr("tool.highlighter")) (6)"),
                (.text, "textformat", "\(tr("tool.text")) (T)"),
                (.stepCounter, "1.circle", "\(tr("tool.step")) (8)"),
                (.mosaic, "checkerboard.rectangle", "\(tr("tool.mosaic")) (9)"),
                (.gaussianBlur, "drop.halffull", "\(tr("tool.blur")) (0)"),
                (.spotlight, "flashlight.on.fill", tr("tool.spotlight")),
                (.smartErase, "eraser.line.dashed", tr("tool.smart_erase")),
                (.curtain, "eye.slash", tr("tool.curtain")),
                (.ruler, "ruler", "\(tr("tool.ruler")) (R)")
            ]
            for (kind, symbol, tip) in tools {
                let btn = makeIconBtn(symbol, tooltip: tip, action: #selector(handleToolClick(_:)))
                btn.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
                toolButtons[kind] = btn
                primaryRow.addArrangedSubview(btn)
            }

            if let lastTool = primaryRow.arrangedSubviews.last {
                primaryRow.setCustomSpacing(5, after: lastTool)
            }
            let div1 = makeDivider()
            primaryRow.addArrangedSubview(div1)
            primaryRow.setCustomSpacing(5, after: div1)

            let uBtn = makeIconBtn("arrow.uturn.backward", tooltip: "\(tr("tool.undo")) (⌘Z)", action: #selector(handleUndoClick))
            let rBtn = makeIconBtn("arrow.uturn.forward", tooltip: "\(tr("tool.redo")) (⇧⌘Z)", action: #selector(handleRedoClick))
            undoButton = uBtn
            redoButton = rBtn
            primaryRow.addArrangedSubview(uBtn)
            primaryRow.addArrangedSubview(rBtn)
            primaryRow.setCustomSpacing(5, after: rBtn)

            let div2 = makeDivider()
            primaryRow.addArrangedSubview(div2)
            primaryRow.setCustomSpacing(5, after: div2)

            let s1xBtn = makeActionPill(
                title: "1x",
                tooltip: tr("tool.downscale_1x"),
                accent: false,
                action: #selector(handleToggle1xClick)
            )
            downscaleButton = s1xBtn
            primaryRow.addArrangedSubview(s1xBtn)

            let shadowSymbol = NSImage(systemSymbolName: "shadow", accessibilityDescription: nil) != nil
                ? "shadow"
                : "square.on.square"
            let shadowBtn = makeIconBtn(
                shadowSymbol,
                tooltip: tr("overlay.window_mode.toggle_shadow"),
                action: #selector(handleToggleShadowClick)
            )
            shadowBtn.isHidden = true
            shadowToggleButton = shadowBtn
            primaryRow.addArrangedSubview(shadowBtn)

            primaryRow.addArrangedSubview(makeIconBtn("arrow.up.and.down.text.horizontal", tooltip: tr("tool.scroll_mode"), action: #selector(handleStartScroll)))
            primaryRow.addArrangedSubview(makeIconBtn("text.viewfinder", tooltip: tr("tool.ocr"), action: #selector(handleRunOCRClick)))
            primaryRow.addArrangedSubview(makeIconBtn("sparkles.rectangle.stack", tooltip: tr("tool.backdrop"), action: #selector(handleBackdropClick)))
            primaryRow.addArrangedSubview(makeIconBtn("macwindow.badge.plus", tooltip: "\(tr("tool.edit_in_window")) (⌘E)", action: #selector(handleOpenEditorClick)))
            primaryRow.addArrangedSubview(makeIconBtn("pin", tooltip: "\(tr("tool.pin")) (P / ⌘T)", action: #selector(handlePinClick)))
            primaryRow.addArrangedSubview(makeIconBtn("square.and.arrow.down", tooltip: "\(tr("tool.save")) (⌘S)", action: #selector(handleSaveClick)))

            let cancelBtn = makeIconBtn("xmark", tooltip: "\(tr("common.cancel")) (Esc)", style: .destructive, action: #selector(handleCancelClick))
            primaryRow.addArrangedSubview(cancelBtn)
            primaryRow.setCustomSpacing(5, after: cancelBtn)

            let copyBtn = makeCopyCTAButton(tooltip: "\(tr("tool.copy")) (Enter)", action: #selector(handleCopyClick))
            primaryRow.addArrangedSubview(copyBtn)

            // Secondary contextual style tier (Swatches + Size −/+ + Fill + Strength)
            for (idx, c) in Self.swatches.enumerated() {
                let b = OverlayToolbarButton(style: .swatch)
                b.swatchColor = c
                b.tag = idx
                b.target = self
                b.action = #selector(handleSwatchClick(_:))
                b.layer?.cornerRadius = 8
                let hex = ColorFormatter.format(c, as: .hex)
                let swatchLabel = L10n.format("a11y.color_swatch", languageOverride: languageOverride, hex)
                b.toolTip = swatchLabel
                b.setAccessibilityLabel(swatchLabel)
                b.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    b.widthAnchor.constraint(equalToConstant: 16),
                    b.heightAnchor.constraint(equalToConstant: 16)
                ])
                colorButtons.append((c, b))
                secondaryRow.addArrangedSubview(b)
            }

            secondaryRow.addArrangedSubview(makeDivider())
            let dec = makeTinyBtn("−", tooltip: tr("a11y.decrease_size"), action: #selector(handleSizeDec))
            let lbl = NSTextField(labelWithString: "3 px")
            lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
            lbl.textColor = .white
            lbl.alignment = .center
            lbl.translatesAutoresizingMaskIntoConstraints = false
            lbl.widthAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
            sizeLabel = lbl
            let inc = makeTinyBtn("+", tooltip: tr("a11y.increase_size"), action: #selector(handleSizeInc))
            secondaryRow.addArrangedSubview(dec)
            secondaryRow.addArrangedSubview(lbl)
            secondaryRow.addArrangedSubview(inc)

            let fillBtn = makeActionPill(
                title: tr("tool.fill"),
                tooltip: tr("tool.fill_tooltip"),
                accent: false,
                action: #selector(handleFillClick)
            )
            filledButton = fillBtn
            secondaryRow.addArrangedSubview(fillBtn)

            let intWrap = NSStackView()
            intWrap.orientation = .horizontal
            intWrap.spacing = 5
            let strengthText = tr("tool.strength")
            let intLbl = NSTextField(labelWithString: strengthText)
            intLbl.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            intLbl.textColor = NSColor.white.withAlphaComponent(0.78)
            let slider = NSSlider(value: 0.65, minValue: 0.1, maxValue: 0.95, target: self, action: #selector(handleIntensitySlide(_:)))
            slider.controlSize = .mini
            slider.isContinuous = true
            slider.refusesFirstResponder = true
            slider.toolTip = strengthText
            slider.setAccessibilityLabel(strengthText)
            slider.translatesAutoresizingMaskIntoConstraints = false
            slider.widthAnchor.constraint(equalToConstant: 78).isActive = true
            intensitySlider = slider
            intWrap.addArrangedSubview(intLbl)
            intWrap.addArrangedSubview(slider)
            intensityBox = intWrap
            secondaryRow.addArrangedSubview(intWrap)

            outerStack.addArrangedSubview(primaryRow)
            outerStack.addArrangedSubview(secondaryRow)
        }

        // Pin ONLY top + leading so `outerStack` never collides with frame size while resizing between 1-tier and 2-tier states.
        addSubview(outerStack)
        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            outerStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
        ])
    }

    func refreshState() {
        let s = stateProvider?() ?? State()

        for (kind, btn) in toolButtons {
            let active = (kind == s.activeTool)
            if btn.isActiveState != active {
                btn.isActiveState = active
            }
        }

        for (color, btn) in colorButtons {
            let active = (color == s.activeColor)
            if btn.isActiveState != active {
                btn.isActiveState = active
            }
        }

        let isText = (s.activeTool == .text || s.activeTool == .stepCounter)
        let nextSizeText = isText ? "\(Int(s.fontSize.rounded())) pt" : "\(Int(s.strokeWidth.rounded())) px"
        if sizeLabel?.stringValue != nextSizeText {
            sizeLabel?.stringValue = nextSizeText
        }

        if let fillBtn = filledButton, fillBtn.isActiveState != s.filled {
            fillBtn.isActiveState = s.filled
        }
        if let scaleBtn = downscaleButton, scaleBtn.isActiveState != s.downscaleTo1x {
            scaleBtn.isActiveState = s.downscaleTo1x
        }

        var layoutChanged = false
        if let shadowBtn = shadowToggleButton {
            let hideShadow = !s.showShadowToggle
            if shadowBtn.isHidden != hideShadow {
                shadowBtn.isHidden = hideShadow
                layoutChanged = true
            }
            if shadowBtn.isActiveState != s.includeWindowShadow {
                shadowBtn.isActiveState = s.includeWindowShadow
            }
        }

        let showIntensity = AnnotationCanvasRenderer.isPixelMutatingKind(s.activeTool) || s.activeTool == .spotlight
        if let intBox = intensityBox, intBox.isHidden != !showIntensity {
            intBox.isHidden = !showIntensity
            layoutChanged = true
        }
        if let slider = intensitySlider, abs(slider.doubleValue - s.intensity) > 1e-4 {
            slider.doubleValue = s.intensity
        }

        if undoButton?.isEnabled != s.canUndo {
            undoButton?.isEnabled = s.canUndo
        }
        if redoButton?.isEnabled != s.canRedo {
            redoButton?.isEnabled = s.canRedo
        }

        if mode != .scrollRegionSelection {
            let hideSecondary = (s.activeTool == .select)
            if secondaryRow.isHidden != hideSecondary {
                secondaryRow.isHidden = hideSecondary
                layoutChanged = true
            }
        }
        if layoutChanged {
            needsLayout = true
        }
    }

    // MARK: - Actions

    @objc private func handleToolClick(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let kind = AnnotationToolKind(rawValue: raw) else { return }
        onSelectTool?(kind)
    }

    @objc private func handleSwatchClick(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Self.swatches.count else { return }
        onSelectColor?(Self.swatches[sender.tag])
    }

    @objc private func handleSizeDec() { onAdjustSize?(-1) }
    @objc private func handleSizeInc() { onAdjustSize?(1) }
    @objc private func handleFillClick() { onToggleFilled?() }

    @objc private func handleIntensitySlide(_ sender: NSSlider) {
        let eventType = NSApp.currentEvent?.type
        let isDragging = (eventType == .leftMouseDragged || eventType == .leftMouseDown)
        onChangeIntensity?(sender.doubleValue, isDragging)
    }

    @objc private func handleToggle1xClick() { onToggleDownscale1x?() }
    @objc private func handleToggleShadowClick() { onToggleWindowShadow?() }
    @objc private func handleUndoClick() { onUndo?() }
    @objc private func handleRedoClick() { onRedo?() }
    @objc private func handleStartScroll() { onAction?(.startScroll) }
    @objc private func handleRunOCRClick() { onAction?(.runOCR) }
    @objc private func handleBackdropClick() { onAction?(.openBackdropEditor) }
    @objc private func handleOpenEditorClick() { onAction?(.openEditor) }
    @objc private func handlePinClick() { onAction?(.pin) }
    @objc private func handleSaveClick() { onAction?(.save) }
    @objc private func handleCopyClick() { onAction?(.copy) }
    @objc private func handleCancelClick() { onCancel?() }

    // MARK: - Control Builders

    private func setStyledTitle(_ btn: NSButton, title: String, font: NSFont, color: NSColor) {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byClipping
        btn.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: para
            ]
        )
    }

    private func makeIconBtn(
        _ symbol: String,
        tooltip: String,
        style: OverlayToolbarButton.VisualStyle = .icon,
        action: Selector
    ) -> OverlayToolbarButton {
        let btn = OverlayToolbarButton(style: style)
        btn.layer?.cornerRadius = 7.5
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.target = self
        btn.action = action
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?.withSymbolConfiguration(cfg)
        btn.imagePosition = .imageOnly
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 25),
            btn.heightAnchor.constraint(equalToConstant: 25)
        ])
        return btn
    }

    private func makeCopyCTAButton(tooltip: String, action: Selector) -> OverlayToolbarButton {
        let btn = OverlayToolbarButton(style: .copyCTA)
        btn.layer?.cornerRadius = 9
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.target = self
        btn.action = action
        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .bold)
        btn.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: tooltip)?.withSymbolConfiguration(cfg)
        btn.imagePosition = .imageOnly
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 36),
            btn.heightAnchor.constraint(equalToConstant: 25)
        ])
        return btn
    }

    private func makeActionPill(title: String, tooltip: String, accent: Bool, action: Selector) -> OverlayToolbarButton {
        let btn = OverlayToolbarButton(style: .pill, horizontalPadding: accent ? 10 : 7)
        btn.isActiveState = accent
        btn.target = self
        btn.action = action
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.layer?.cornerRadius = 8
        setStyledTitle(
            btn,
            title: title,
            font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            color: .white
        )
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 24),
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: accent ? 96 : 28)
        ])
        return btn
    }

    private func makeTinyBtn(_ title: String, tooltip: String, action: Selector) -> OverlayToolbarButton {
        let btn = OverlayToolbarButton(style: .tiny)
        btn.target = self
        btn.action = action
        btn.toolTip = tooltip
        btn.setAccessibilityLabel(tooltip)
        btn.layer?.cornerRadius = 6
        setStyledTitle(btn, title: title, font: NSFont.systemFont(ofSize: 11, weight: .bold), color: .white)
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 20),
            btn.heightAnchor.constraint(equalToConstant: 20)
        ])
        return btn
    }

    private func makeDivider() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 15)
        ])
        return v
    }
}

// MARK: - First-Click Reliable Liquid Glass Toolbar Button

@MainActor
private final class OverlayToolbarButton: NSButton {
    enum VisualStyle {
        case icon
        case pill
        case tiny
        case copyCTA
        case destructive
        case swatch
    }

    private static let liquidBlueCG = NSColor(srgbRed: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 1.0).cgColor
    private static let liquidBlueHoverCG = NSColor(srgbRed: 41.0 / 255.0, green: 151.0 / 255.0, blue: 1.0, alpha: 1.0).cgColor

    let visualStyle: VisualStyle
    private let horizontalPadding: CGFloat
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovered: Bool = false

    var isActiveState: Bool = false {
        didSet { refreshVisualStyle() }
    }

    var swatchColor: RGBA8Color? {
        didSet { refreshVisualStyle() }
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                isHovered = false
            }
            refreshVisualStyle()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(style: VisualStyle, horizontalPadding: CGFloat = 0) {
        self.visualStyle = style
        self.horizontalPadding = horizontalPadding
        super.init(frame: .zero)
        isBordered = false
        title = ""
        wantsLayer = true
        refusesFirstResponder = true
        refreshVisualStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        var size = super.intrinsicContentSize
        if horizontalPadding > 0 {
            size.width += horizontalPadding * 2.0
        }
        return size
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        refreshVisualStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshVisualStyle()
    }

    private func refreshVisualStyle() {
        switch visualStyle {
        case .icon:
            if isActiveState {
                layer?.backgroundColor = Self.liquidBlueCG
                layer?.borderWidth = 0.75
                layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
                contentTintColor = .white
            } else if !isEnabled {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                contentTintColor = NSColor.white.withAlphaComponent(0.32)
            } else if isHovered {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.15).cgColor
                layer?.borderWidth = 0
                contentTintColor = .white
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                contentTintColor = NSColor.white.withAlphaComponent(0.90)
            }

        case .destructive:
            layer?.borderWidth = 0
            if isHovered && isEnabled {
                layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 69.0 / 255.0, blue: 58.0 / 255.0, alpha: 0.30).cgColor
                contentTintColor = .white
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                contentTintColor = NSColor.white.withAlphaComponent(0.86)
            }

        case .copyCTA:
            layer?.backgroundColor = isHovered ? Self.liquidBlueHoverCG : Self.liquidBlueCG
            layer?.borderWidth = 0.75
            layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.34 : 0.24).cgColor
            contentTintColor = .white

        case .pill:
            if isActiveState {
                layer?.backgroundColor = isHovered ? Self.liquidBlueHoverCG : Self.liquidBlueCG
                layer?.borderWidth = 0.75
                layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
            } else if isHovered && isEnabled {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            } else {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = NSColor.white.withAlphaComponent(0.10).cgColor
            }

        case .tiny:
            layer?.borderWidth = 0
            layer?.backgroundColor = isHovered && isEnabled
                ? NSColor.white.withAlphaComponent(0.22).cgColor
                : NSColor.white.withAlphaComponent(0.12).cgColor

        case .swatch:
            if let c = swatchColor {
                layer?.backgroundColor = AnnotationCanvasRenderer.cgColor(from: c)
                let isVeryLight = (c.r > 230 && c.g > 230 && c.b > 230)
                if isActiveState {
                    layer?.borderColor = isVeryLight
                        ? Self.liquidBlueCG
                        : NSColor.white.withAlphaComponent(0.98).cgColor
                    layer?.borderWidth = 2.25
                } else if isHovered {
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.75).cgColor
                    layer?.borderWidth = 1.5
                } else {
                    layer?.borderColor = NSColor.white.withAlphaComponent(0.36).cgColor
                    layer?.borderWidth = 1.0
                }
            }
        }
    }
}
