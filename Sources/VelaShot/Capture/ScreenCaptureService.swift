import AppKit
import ApplicationServices
import CoreGraphics
import CoreVideo
import Foundation
import ScreenCaptureKit
import VelaShotCore

/// Errors thrown by `ScreenCaptureService` when screen capture prerequisites or operations fail.
public enum ScreenCaptureError: LocalizedError, Sendable {
    case permissionDenied
    case displayNotFound(CGDirectDisplayID)
    case windowNotFound(CGWindowID)
    case emptyCaptureRegion
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return L10n.tr("permission.screen_recording.prompt_needed")
        case .displayNotFound(let id):
            return L10n.pick(
                zh: "显示器 \(id) 当前不可用于截图。",
                en: "Display \(id) is not available for capture."
            )
        case .windowNotFound(let id):
            return L10n.pick(
                zh: "窗口 \(id) 当前不可用于截图。",
                en: "Window \(id) is not available for capture."
            )
        case .emptyCaptureRegion:
            return L10n.pick(
                zh: "截图区域为空。",
                en: "Capture region is empty."
            )
        case .captureFailed(let detail):
            let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            let template = L10n.tr("capture.failed")
            if template.contains("%@") {
                return String(format: template, locale: Locale.current, trimmed)
            }
            return trimmed.isEmpty ? template : "\(template): \(trimmed)"
        }
    }
}

/// Captured native-resolution still frame for a single display.
public struct CapturedDisplayFrame: @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    public let descriptor: DisplayDescriptor
    public let image: CGImage

    public init(displayID: CGDirectDisplayID, descriptor: DisplayDescriptor, image: CGImage) {
        self.displayID = displayID
        self.descriptor = descriptor
        self.image = image
    }
}

/// Z-ordered on-screen application window metadata used for hover auto-selection and multi-window capture.
public struct WindowCandidate: Equatable, Sendable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let ownerName: String
    public let title: String
    public let globalRect: DisplayGlobalRect
    public let zOrder: Int
    public let windowLayer: Int

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t = 0,
        ownerName: String,
        title: String,
        globalRect: DisplayGlobalRect,
        zOrder: Int,
        windowLayer: Int = 0
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.title = title
        self.globalRect = globalRect
        self.zOrder = zOrder
        self.windowLayer = windowLayer
    }
}

/// Frozen multi-display snapshot plus front-to-back window geometry captured at overlay activation time.
public struct CaptureSnapshot: @unchecked Sendable {
    public let layout: DisplayLayoutSnapshot
    public let displayFrames: [CapturedDisplayFrame]
    public let windows: [WindowCandidate]
    public let capturedAt: Date
    /// Cached `SCShareableContent` captured alongside the displays so single/multi-window confirmation
    /// skips a redundant `SCShareableContent` XPC round-trip (released automatically on overlay dismiss).
    internal let shareableContent: SCShareableContent?

    public init(
        layout: DisplayLayoutSnapshot,
        displayFrames: [CapturedDisplayFrame],
        windows: [WindowCandidate],
        capturedAt: Date = Date()
    ) {
        self.layout = layout
        self.displayFrames = displayFrames
        self.windows = windows
        self.capturedAt = capturedAt
        self.shareableContent = nil
    }

    internal init(
        layout: DisplayLayoutSnapshot,
        displayFrames: [CapturedDisplayFrame],
        windows: [WindowCandidate],
        capturedAt: Date = Date(),
        shareableContent: SCShareableContent?
    ) {
        self.layout = layout
        self.displayFrames = displayFrames
        self.windows = windows
        self.capturedAt = capturedAt
        self.shareableContent = shareableContent
    }

    /// Looks up the captured `CGImage` for a specific display ID.
    public func image(for displayID: CGDirectDisplayID) -> CGImage? {
        displayFrames.first(where: { $0.displayID == displayID })?.image
    }

    /// Looks up the full `CapturedDisplayFrame` for a specific display ID.
    public func frame(for displayID: CGDirectDisplayID) -> CapturedDisplayFrame? {
        displayFrames.first(where: { $0.displayID == displayID })
    }

    /// Returns the frontmost (lowest `zOrder`) window candidate containing `globalPoint`.
    public func topmostWindow(at globalPoint: Point2D) -> WindowCandidate? {
        windows
            .filter { $0.globalRect.rawRect.contains(globalPoint) }
            .min(by: { $0.zOrder < $1.zOrder })
    }
}

/// Modern macOS 15+ ScreenCaptureKit & Accessibility capture service for VelaShot.
/// PRIVACY INVARIANT: Never logs captured pixel data, window titles, or sensitive user content.
public final class ScreenCaptureService: @unchecked Sendable {
    private struct UncheckedCGWindowListBox: @unchecked Sendable {
        let entries: [[String: Any]]?
    }

    private let logger: MemoryLogRing?
    private let ownPID: pid_t

    private static let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
    /// Immortal strong reference required because `SCStreamConfiguration.backgroundColor` is `assign` (`unowned(unsafe)`).
    private static let clearCGColor: CGColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0)
    private static let probeAttributesCF: CFArray = [
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
        kAXParentAttribute as CFString,
        kAXRoleAttribute as CFString
    ] as CFArray
    private static let prescanAttributesCF: CFArray = [
        kAXPositionAttribute as CFString,
        kAXSizeAttribute as CFString,
        kAXVisibleChildrenAttribute as CFString,
        kAXChildrenAttribute as CFString,
        kAXRoleAttribute as CFString
    ] as CFArray

    public init(logger: MemoryLogRing? = nil) {
        self.logger = logger
        self.ownPID = ProcessInfo.processInfo.processIdentifier
    }

    /// Builds an accurate multi-display topology snapshot from `NSScreen.screens`, `CGDisplayBounds`,
    /// and `CGMainDisplayID()`.
    public func currentDisplayLayout() -> DisplayLayoutSnapshot {
        let mainDisplayID = CGMainDisplayID()

        if Thread.isMainThread {
            let screens = NSScreen.screens
            if !screens.isEmpty {
                var descriptors: [DisplayDescriptor] = []
                descriptors.reserveCapacity(screens.count)

                for screen in screens {
                    guard let screenNumber = screen.deviceDescription[Self.screenNumberKey] as? NSNumber else {
                        continue
                    }
                    let displayID = CGDirectDisplayID(screenNumber.uint32Value)
                    let cgBounds = CGDisplayBounds(displayID)
                    let appKitFrame = AppKitRect(
                        x: screen.frame.origin.x,
                        y: screen.frame.origin.y,
                        width: screen.frame.size.width,
                        height: screen.frame.size.height
                    )
                    let globalFrame = DisplayGlobalRect(
                        x: cgBounds.origin.x,
                        y: cgBounds.origin.y,
                        width: cgBounds.size.width,
                        height: cgBounds.size.height
                    )
                    let scale = max(1.0, Double(screen.backingScaleFactor))
                    descriptors.append(
                        DisplayDescriptor(
                            id: displayID,
                            isPrimary: displayID == mainDisplayID,
                            appKitFrame: appKitFrame,
                            globalFrame: globalFrame,
                            scaleFactor: scale
                        )
                    )
                }

                if !descriptors.isEmpty {
                    descriptors.sort { lhs, rhs in
                        if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
                        return lhs.id < rhs.id
                    }
                    return DisplayLayoutSnapshot(displays: descriptors)
                }
            }
        }

        // Thread-safe CoreGraphics fallback when called off-main-thread or before AppKit screens populate.
        return buildCoreGraphicsDisplayLayout(mainDisplayID: mainDisplayID)
    }

    /// Captures all online displays concurrently via `SCScreenshotManager.captureImage` while excluding
    /// VelaShot's own windows and any explicitly provided `excludingWindowIDs`, and extracts a z-ordered
    /// list of on-screen application `WindowCandidate`s.
    public func captureAllDisplays(
        excludingWindowIDs: Set<CGWindowID> = [],
        includeCursor: Bool = false
    ) async throws -> CaptureSnapshot {
        // Kick off WindowServer's front-to-back CGWindowList IPC and MainActor display layout lookup
        // concurrently with SCShareableContent discovery and SCScreenshotManager display captures.
        async let cgWindowListBox = Self.fetchOnScreenCGWindowList()
        async let layoutTask = MainActor.run { self.currentDisplayLayout() }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let layout = await layoutTask

        let excludedWindows = content.windows.filter { window in
            excludingWindowIDs.contains(window.windowID) || window.owningApplication?.processID == ownPID
        }

        let displayLookup = Dictionary(uniqueKeysWithValues: layout.displays.map { ($0.id, $0) })
        let primaryHeight = layout.primaryHeight > 0 ? layout.primaryHeight : Double(CGDisplayBounds(CGMainDisplayID()).height)
        let mainDisplayID = CGMainDisplayID()

        var descriptorsByID = displayLookup
        let captureTargets: [(scDisplay: SCDisplay, descriptor: DisplayDescriptor)] = content.displays.map { scDisplay in
            if let existing = descriptorsByID[scDisplay.displayID] {
                return (scDisplay, existing)
            }
            let synthesized = synthesizeDescriptor(
                for: scDisplay,
                mainDisplayID: mainDisplayID,
                primaryHeight: primaryHeight
            )
            descriptorsByID[scDisplay.displayID] = synthesized
            return (scDisplay, synthesized)
        }

        let frames: [CapturedDisplayFrame] = try await withThrowingTaskGroup(
            of: CapturedDisplayFrame.self,
            returning: [CapturedDisplayFrame].self
        ) { group in
            for target in captureTargets {
                let scDisplay = target.scDisplay
                let descriptor = target.descriptor
                group.addTask {
                    let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)
                    filter.includeMenuBar = true

                    let filterScale = Double(filter.pointPixelScale)
                    let effectiveScale = filterScale > 0 ? filterScale : descriptor.scaleFactor
                    let pixelW = max(1, Int((Double(scDisplay.width) * effectiveScale).rounded()))
                    let pixelH = max(1, Int((Double(scDisplay.height) * effectiveScale).rounded()))

                    let config = SCStreamConfiguration()
                    config.width = pixelW
                    config.height = pixelH
                    config.showsCursor = includeCursor
                    config.captureResolution = .best
                    config.pixelFormat = kCVPixelFormatType_32BGRA

                    let image = try await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    )
                    let measuredScale = Double(image.width) / max(1.0, descriptor.globalFrame.width)
                    let resolvedScale: Double
                    if measuredScale.isFinite && measuredScale > 0 {
                        resolvedScale = abs(measuredScale - effectiveScale) < 0.02 ? effectiveScale : measuredScale
                    } else {
                        resolvedScale = effectiveScale
                    }
                    let reconciledDescriptor = DisplayDescriptor(
                        id: descriptor.id,
                        isPrimary: descriptor.isPrimary,
                        appKitFrame: descriptor.appKitFrame,
                        globalFrame: descriptor.globalFrame,
                        scaleFactor: resolvedScale
                    )
                    return CapturedDisplayFrame(
                        displayID: scDisplay.displayID,
                        descriptor: reconciledDescriptor,
                        image: image
                    )
                }
            }

            var collected: [CapturedDisplayFrame] = []
            collected.reserveCapacity(captureTargets.count)
            for try await frame in group {
                collected.append(frame)
            }
            return collected
        }

        let sortedFrames = frames.sorted { lhs, rhs in
            if lhs.descriptor.isPrimary != rhs.descriptor.isPrimary {
                return lhs.descriptor.isPrimary
            }
            return lhs.displayID < rhs.displayID
        }

        let preFetchedCGWindowList = (await cgWindowListBox).entries
        let finalLayout = DisplayLayoutSnapshot(displays: sortedFrames.map(\.descriptor))
        let candidates = extractWindowCandidates(
            from: content.windows,
            displays: finalLayout.displays,
            excludingWindowIDs: excludingWindowIDs,
            preFetchedCGWindowList: preFetchedCGWindowList
        )

        logger?.info(
            "Captured all displays: displays=\(sortedFrames.count), candidates=\(candidates.count), includeCursor=\(includeCursor)",
            category: "capture"
        )

        return CaptureSnapshot(
            layout: finalLayout,
            displayFrames: sortedFrames,
            windows: candidates,
            capturedAt: Date(),
            shareableContent: content
        )
    }

    /// Captures a single desktop-independent window preserving native macOS rounded corners and
    /// alpha transparency without desktop clutter. Reuses `snapshot.shareableContent` when supplied
    /// to avoid a redundant `SCShareableContent` XPC call.
    public func captureIndependentWindow(
        windowID: CGWindowID,
        includeShadow: Bool = false,
        snapshot: CaptureSnapshot? = nil
    ) async throws -> (image: CGImage, scale: Double)? {
        let layout: DisplayLayoutSnapshot
        if let snapshot {
            layout = snapshot.layout
        } else {
            layout = await MainActor.run { self.currentDisplayLayout() }
        }

        let scWindow: SCWindow
        if let cached = snapshot?.shareableContent?.windows.first(where: { $0.windowID == windowID }) {
            scWindow = cached
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let found = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }
            scWindow = found
        }

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let fallbackDisplay = layout.primaryOverlapDisplay(
            for: DisplayGlobalRect(
                x: scWindow.frame.origin.x,
                y: scWindow.frame.origin.y,
                width: scWindow.frame.size.width,
                height: scWindow.frame.size.height
            )
        )
        let filterScale = Double(filter.pointPixelScale)
        let scale = filterScale > 0 ? filterScale : (fallbackDisplay?.scaleFactor ?? 2.0)

        let baseSize = (filter.contentRect.width > 0 && filter.contentRect.height > 0)
            ? filter.contentRect.size
            : scWindow.frame.size
        guard baseSize.width > 0, baseSize.height > 0 else {
            return nil
        }

        let config = SCStreamConfiguration()
        config.width = max(1, Int((Double(baseSize.width) * scale).rounded()))
        config.height = max(1, Int((Double(baseSize.height) * scale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsSingleWindow = !includeShadow
        config.shouldBeOpaque = false
        config.ignoreGlobalClipSingleWindow = true
        config.scalesToFit = false
        config.preservesAspectRatio = true
        config.backgroundColor = Self.clearCGColor

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        logger?.info(
            "Captured independent window: size=\(image.width)x\(image.height), shadow=\(includeShadow)",
            category: "capture"
        )
        return (image: image, scale: scale)
    }

    /// Captures a combined subset of windows cropped to `unionGlobalRect`, with optional transparent
    /// background (`includeWallpaper == false`) or desktop wallpaper preserved (`includeWallpaper == true`).
    /// Reuses `snapshot.shareableContent` when supplied to avoid a redundant `SCShareableContent` XPC call.
    public func captureMultiWindows(
        windowIDs: [CGWindowID],
        unionGlobalRect: DisplayGlobalRect,
        includeWallpaper: Bool = false,
        snapshot: CaptureSnapshot? = nil
    ) async throws -> (image: CGImage, scale: Double)? {
        let stdUnion = unionGlobalRect.standardized
        let idSet = Set(windowIDs)
        guard !idSet.isEmpty, !stdUnion.isEmpty else {
            return nil
        }

        let layout: DisplayLayoutSnapshot
        if let snapshot {
            layout = snapshot.layout
        } else {
            layout = await MainActor.run { self.currentDisplayLayout() }
        }
        let content: SCShareableContent
        if let cached = snapshot?.shareableContent {
            content = cached
        } else {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        }

        let includedWindows = content.windows.filter { idSet.contains($0.windowID) }
        guard !includedWindows.isEmpty else {
            return nil
        }

        let overlappingDisplays = layout.displays.filter { descriptor in
            !stdUnion.rawRect.intersection(descriptor.globalFrame.rawRect).isEmpty
        }
        guard let primaryTarget = layout.primaryOverlapDisplay(for: stdUnion) ?? overlappingDisplays.first else {
            return nil
        }

        // Fast single-display path (most common case).
        if overlappingDisplays.count <= 1 {
            guard let scDisplay = content.displays.first(where: { $0.displayID == primaryTarget.id }) else {
                return nil
            }
            guard let slice = try await captureMultiWindowsSlice(
                on: scDisplay,
                descriptor: primaryTarget,
                allWindows: content.windows,
                includedWindows: includedWindows,
                includedIDs: idSet,
                globalCropRect: stdUnion,
                includeWallpaper: includeWallpaper
            ) else {
                return nil
            }
            logger?.info(
                "Captured multi-window subset: windows=\(includedWindows.count), size=\(slice.image.width)x\(slice.image.height)",
                category: "capture"
            )
            return (image: slice.image, scale: slice.scale)
        }

        // Multi-display composite path when combined windows span multiple displays.
        var capturedSlices: [(clipped: Rect2D, image: CGImage, scale: Double)] = []
        capturedSlices.reserveCapacity(overlappingDisplays.count)
        for descriptor in overlappingDisplays {
            guard let scDisplay = content.displays.first(where: { $0.displayID == descriptor.id }) else {
                continue
            }
            let clipped = stdUnion.rawRect.intersection(descriptor.globalFrame.rawRect)
            guard !clipped.isEmpty else { continue }

            if let slice = try await captureMultiWindowsSlice(
                on: scDisplay,
                descriptor: descriptor,
                allWindows: content.windows,
                includedWindows: includedWindows,
                includedIDs: idSet,
                globalCropRect: DisplayGlobalRect(clipped),
                includeWallpaper: includeWallpaper
            ) {
                capturedSlices.append((clipped: clipped, image: slice.image, scale: slice.scale))
            }
        }

        guard !capturedSlices.isEmpty else { return nil }

        let targetScale = capturedSlices.map(\.scale).max() ?? primaryTarget.scaleFactor
        let canvasW = max(1, Int((stdUnion.width * targetScale).rounded()))
        let canvasH = max(1, Int((stdUnion.height * targetScale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.clear(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
        context.interpolationQuality = .high

        for slice in capturedSlices {
            let dstX = (slice.clipped.x - stdUnion.x) * targetScale
            // CGContext drawing coordinates have origin at bottom-left.
            let dstY = Double(canvasH) - ((slice.clipped.y - stdUnion.y) + slice.clipped.height) * targetScale
            let dstW = slice.clipped.width * targetScale
            let dstH = slice.clipped.height * targetScale
            context.draw(slice.image, in: CGRect(x: dstX, y: dstY, width: dstW, height: dstH))
        }

        guard let composite = context.makeImage() else {
            return nil
        }
        logger?.info(
            "Captured multi-display multi-window composite: windows=\(includedWindows.count), size=\(composite.width)x\(composite.height)",
            category: "capture"
        )
        return (image: composite, scale: targetScale)
    }

    /// Captures an exact global display rectangle (used by Refresh Pin and delayed capture),
    /// excluding VelaShot's own windows plus any explicitly specified `excludingWindowIDs`,
    /// and compositing across multiple displays when `rect` spans display seams.
    public func captureGlobalRect(
        _ rect: DisplayGlobalRect,
        excludingWindowIDs: Set<CGWindowID> = [],
        includeCursor: Bool = false
    ) async throws -> (image: CGImage, displayID: UInt32, scale: Double)? {
        let stdRect = rect.standardized
        guard !stdRect.isEmpty else { return nil }

        let layout = await MainActor.run { self.currentDisplayLayout() }
        let overlappingDisplays = layout.displays.filter { descriptor in
            !stdRect.rawRect.intersection(descriptor.globalFrame.rawRect).isEmpty
        }
        guard let primaryTarget = layout.primaryOverlapDisplay(for: stdRect) ?? overlappingDisplays.first else {
            return nil
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let excludedWindows = content.windows.filter { window in
            excludingWindowIDs.contains(window.windowID) || window.owningApplication?.processID == ownPID
        }

        // Fast single-display path.
        if overlappingDisplays.count <= 1 {
            let clipped = stdRect.rawRect.intersection(primaryTarget.globalFrame.rawRect)
            guard !clipped.isEmpty,
                  let scDisplay = content.displays.first(where: { $0.displayID == primaryTarget.id }),
                  let slice = try await captureGlobalRectSlice(
                      on: scDisplay,
                      descriptor: primaryTarget,
                      clippedGlobalRect: clipped,
                      excludedWindows: excludedWindows,
                      includeCursor: includeCursor
                  ) else {
                return nil
            }

            logger?.info(
                "Captured global rect: display=\(primaryTarget.id), size=\(slice.image.width)x\(slice.image.height)",
                category: "capture"
            )
            return (image: slice.image, displayID: primaryTarget.id, scale: slice.scale)
        }

        // Multi-display composite path when `rect` spans multiple displays.
        var capturedSlices: [(clipped: Rect2D, image: CGImage, scale: Double)] = []
        capturedSlices.reserveCapacity(overlappingDisplays.count)
        for descriptor in overlappingDisplays {
            guard let scDisplay = content.displays.first(where: { $0.displayID == descriptor.id }) else {
                continue
            }
            let clipped = stdRect.rawRect.intersection(descriptor.globalFrame.rawRect)
            guard !clipped.isEmpty else { continue }

            if let slice = try await captureGlobalRectSlice(
                on: scDisplay,
                descriptor: descriptor,
                clippedGlobalRect: clipped,
                excludedWindows: excludedWindows,
                includeCursor: includeCursor
            ) {
                capturedSlices.append((clipped: clipped, image: slice.image, scale: slice.scale))
            }
        }

        guard !capturedSlices.isEmpty else { return nil }

        let targetScale = capturedSlices.map(\.scale).max() ?? primaryTarget.scaleFactor
        let canvasW = max(1, Int((stdRect.width * targetScale).rounded()))
        let canvasH = max(1, Int((stdRect.height * targetScale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        context.clear(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
        context.interpolationQuality = .high

        for slice in capturedSlices {
            let dstX = (slice.clipped.x - stdRect.x) * targetScale
            // CGContext drawing coordinates have origin at bottom-left.
            let dstY = Double(canvasH) - ((slice.clipped.y - stdRect.y) + slice.clipped.height) * targetScale
            let dstW = slice.clipped.width * targetScale
            let dstH = slice.clipped.height * targetScale
            context.draw(slice.image, in: CGRect(x: dstX, y: dstY, width: dstW, height: dstH))
        }

        guard let composite = context.makeImage() else {
            return nil
        }

        logger?.info(
            "Captured multi-display global rect: displays=\(capturedSlices.count), primaryDisplay=\(primaryTarget.id), size=\(composite.width)x\(composite.height)",
            category: "capture"
        )
        return (image: composite, displayID: primaryTarget.id, scale: targetScale)
    }

    /// Queries the macOS Accessibility tree at `globalPoint` with a strict IPC messaging timeout,
    /// returning the deepest valid UI element rectangle.
    /// Immediately returns `nil` when Accessibility permission is not granted (graceful degradation).
    public func detectAccessibilityElementRect(
        at globalPoint: Point2D,
        targetPID: pid_t? = nil,
        timeoutSeconds: TimeInterval = 0.09
    ) -> DisplayGlobalRect? {
        detectAccessibilityHierarchy(
            at: globalPoint,
            targetPID: targetPID,
            windowRect: nil,
            timeoutSeconds: timeoutSeconds
        ).first
    }

    /// Queries the macOS Accessibility element at `globalPoint` and walks its ancestor chain using
    /// single-IPC `AXUIElementCopyMultipleAttributeValues` calls, returning nested element rectangles
    /// ordered from deepest leaf to broadest sub-window container (clipped to `windowRect` when given).
    public func detectAccessibilityHierarchy(
        at globalPoint: Point2D,
        targetPID: pid_t? = nil,
        windowRect: DisplayGlobalRect? = nil,
        timeoutSeconds: TimeInterval = 0.085
    ) -> [DisplayGlobalRect] {
        guard AXIsProcessTrusted() else {
            return []
        }
        guard globalPoint.x.isFinite, globalPoint.y.isFinite else {
            return []
        }

        let rootElement: AXUIElement
        if let targetPID {
            guard targetPID != ownPID else {
                return []
            }
            if targetPID > 0 {
                rootElement = AXUIElementCreateApplication(targetPID)
            } else {
                rootElement = AXUIElementCreateSystemWide()
            }
        } else {
            rootElement = AXUIElementCreateSystemWide()
        }

        let clampedTimeout = Float(max(0.04, min(1.0, timeoutSeconds)))
        AXUIElementSetMessagingTimeout(rootElement, clampedTimeout)

        var elementRef: AXUIElement?
        let copyResult = AXUIElementCopyElementAtPosition(
            rootElement,
            Float(globalPoint.x),
            Float(globalPoint.y),
            &elementRef
        )
        guard copyResult == .success, let leafElement = elementRef else {
            return []
        }

        var elementPID: pid_t = 0
        if AXUIElementGetPid(leafElement, &elementPID) == .success, elementPID == ownPID {
            return []
        }

        let deadline = ProcessInfo.processInfo.systemUptime + min(0.035, Double(clampedTimeout))
        let clipRect = windowRect?.standardized.rawRect
        var results: [DisplayGlobalRect] = []
        results.reserveCapacity(8)

        var current: AXUIElement? = leafElement
        var hop = 0
        let maxHops = 8

        while let el = current, hop < maxHops {
            if hop > 0 && ProcessInfo.processInfo.systemUptime >= deadline {
                break
            }
            hop += 1
            AXUIElementSetMessagingTimeout(el, clampedTimeout)

            let info = readAXProbeAttributes(from: el)
            if let role = info.role,
               role == (kAXApplicationRole as String) || role == (kAXSystemWideRole as String) {
                break
            }

            if let rect = info.rect {
                let effective: Rect2D
                if let clip = clipRect {
                    effective = rect.rawRect.intersection(clip)
                } else {
                    effective = rect.rawRect
                }

                let inflatedContains =
                    globalPoint.x >= effective.minX - 2.0 && globalPoint.x <= effective.maxX + 2.0 &&
                    globalPoint.y >= effective.minY - 2.0 && globalPoint.y <= effective.maxY + 2.0

                if effective.width >= 8.0 && effective.height >= 8.0 && inflatedContains {
                    let candidate = DisplayGlobalRect(effective)
                    let isDuplicate = results.contains {
                        HoverTargetIndex.rectsNearlyEqual($0.rawRect, candidate.rawRect, tolerance: 2.0)
                    }
                    if !isDuplicate {
                        results.append(candidate)
                    }
                }
            }

            if info.role == (kAXWindowRole as String) {
                break
            }
            current = info.parent
        }

        return results
    }

    /// Performs a fast, strictly time-budgeted breadth-first scan of an application window's top-level
    /// Accessibility UI containers (toolbars, sidebars, tabs, panes, sheets, cards, primary buttons)
    /// so hovering over the frozen screen resolves sub-elements synchronously at 120Hz with zero IPC lag.
    public func prescanAccessibilityWindowElements(
        pid: pid_t,
        windowRect: DisplayGlobalRect,
        maxDepth: Int = 4,
        maxElements: Int = 200,
        timeBudgetSeconds: TimeInterval = 0.042
    ) -> [DisplayGlobalRect] {
        guard AXIsProcessTrusted(), pid > 0, pid != ownPID else {
            return []
        }

        let targetRaw = windowRect.standardized.rawRect
        guard targetRaw.width >= 20, targetRaw.height >= 20 else {
            return []
        }

        let startUptime = ProcessInfo.processInfo.systemUptime
        let deadline = startUptime + max(0.015, min(0.12, timeBudgetSeconds))
        let ipcTimeout: Float = 0.055

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, ipcTimeout)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = extractAXElements(from: windowsRef),
              !axWindows.isEmpty else {
            return []
        }

        // Locate the AXWindow matching `windowRect` (check up to 12 windows within time budget).
        var matchedWindowChildren: [AXUIElement]?
        var bestMatchError = Double.greatestFiniteMagnitude
        for candidateWin in axWindows.prefix(12) {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                break
            }
            AXUIElementSetMessagingTimeout(candidateWin, ipcTimeout)
            let attrs = readAXPrescanAttributes(from: candidateWin)
            guard let r = attrs.rect?.rawRect else { continue }
            let err = max(
                max(abs(r.minX - targetRaw.minX), abs(r.minY - targetRaw.minY)),
                max(abs(r.maxX - targetRaw.maxX), abs(r.maxY - targetRaw.maxY))
            )
            if err <= 8.0 && err < bestMatchError {
                bestMatchError = err
                matchedWindowChildren = attrs.children
                if err <= 2.0 {
                    break
                }
            }
        }

        guard let rootChildren = matchedWindowChildren, !rootChildren.isEmpty else {
            return []
        }

        var collected: [DisplayGlobalRect] = []
        collected.reserveCapacity(min(maxElements, 128))

        var queue: [(element: AXUIElement, depth: Int)] = []
        queue.reserveCapacity(128)
        for child in rootChildren.prefix(48) {
            queue.append((child, 1))
        }

        var head = 0
        var visited = 0
        let maxVisited = max(maxElements * 2, 260)

        while head < queue.count && collected.count < maxElements && visited < maxVisited {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                break
            }
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            AXUIElementSetMessagingTimeout(el, ipcTimeout)
            let attrs = readAXPrescanAttributes(from: el)

            var intersectsWindow = true
            if let rect = attrs.rect {
                let clipped = rect.rawRect.intersection(targetRaw)
                if clipped.isEmpty {
                    intersectsWindow = false
                } else if clipped.width >= 12.0 && clipped.height >= 12.0 {
                    if !HoverTargetIndex.rectsNearlyEqual(clipped, targetRaw, tolerance: 2.5) {
                        collected.append(DisplayGlobalRect(clipped))
                    }
                }
            }

            guard depth < maxDepth else { continue }

            // Skip recursing into off-screen subtrees (unless it's a scroll/group wrapper whose children may overlap).
            let isContainerRole = attrs.role == (kAXScrollAreaRole as String)
                || attrs.role == (kAXGroupRole as String)
                || attrs.role == (kAXSplitGroupRole as String)
                || attrs.role == (kAXTabGroupRole as String)
                || attrs.role == (kAXToolbarRole as String)
                || attrs.role == (kAXSheetRole as String)
            guard intersectsWindow || isContainerRole else { continue }

            let children = attrs.children
            if !children.isEmpty {
                let fanoutCap = (depth <= 2) ? 40 : 24
                for child in children.prefix(fanoutCap) {
                    if queue.count >= maxVisited {
                        break
                    }
                    queue.append((child, depth + 1))
                }
            }
        }

        return collected
    }

    // MARK: - Private Helpers

    private func captureGlobalRectSlice(
        on scDisplay: SCDisplay,
        descriptor: DisplayDescriptor,
        clippedGlobalRect: Rect2D,
        excludedWindows: [SCWindow],
        includeCursor: Bool
    ) async throws -> (image: CGImage, scale: Double)? {
        guard !clippedGlobalRect.isEmpty else { return nil }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedWindows)
        filter.includeMenuBar = true

        let localSourceRect = CGRect(
            x: clippedGlobalRect.x - descriptor.globalFrame.x,
            y: clippedGlobalRect.y - descriptor.globalFrame.y,
            width: clippedGlobalRect.width,
            height: clippedGlobalRect.height
        )
        let filterScale = Double(filter.pointPixelScale)
        let scale = filterScale > 0 ? filterScale : descriptor.scaleFactor

        let config = SCStreamConfiguration()
        config.sourceRect = localSourceRect
        config.width = max(1, Int((Double(localSourceRect.width) * scale).rounded()))
        config.height = max(1, Int((Double(localSourceRect.height) * scale).rounded()))
        config.showsCursor = includeCursor
        config.captureResolution = .best
        config.pixelFormat = kCVPixelFormatType_32BGRA

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
        return (image: image, scale: scale)
    }

    private func captureMultiWindowsSlice(
        on scDisplay: SCDisplay,
        descriptor: DisplayDescriptor,
        allWindows: [SCWindow],
        includedWindows: [SCWindow],
        includedIDs: Set<CGWindowID>,
        globalCropRect: DisplayGlobalRect,
        includeWallpaper: Bool
    ) async throws -> (image: CGImage, scale: Double)? {
        let clipped = globalCropRect.standardized.rawRect.intersection(descriptor.globalFrame.rawRect)
        guard !clipped.isEmpty else { return nil }

        let filter: SCContentFilter
        if includeWallpaper {
            let excluded = allWindows.filter { window in
                !includedIDs.contains(window.windowID) && window.windowLayer >= 0
            }
            filter = SCContentFilter(display: scDisplay, excludingWindows: excluded)
            filter.includeMenuBar = false
        } else {
            filter = SCContentFilter(display: scDisplay, including: includedWindows)
            filter.includeMenuBar = false
        }

        let localSourceRect = CGRect(
            x: clipped.x - descriptor.globalFrame.x,
            y: clipped.y - descriptor.globalFrame.y,
            width: clipped.width,
            height: clipped.height
        )
        let filterScale = Double(filter.pointPixelScale)
        let scale = filterScale > 0 ? filterScale : descriptor.scaleFactor

        let config = SCStreamConfiguration()
        config.sourceRect = localSourceRect
        config.width = max(1, Int((Double(localSourceRect.width) * scale).rounded()))
        config.height = max(1, Int((Double(localSourceRect.height) * scale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsDisplay = !includeWallpaper
        config.shouldBeOpaque = includeWallpaper
        config.backgroundColor = Self.clearCGColor

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
        return (image: image, scale: scale)
    }

    private nonisolated static func fetchOnScreenCGWindowList() async -> UncheckedCGWindowListBox {
        let entries = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]]
        return UncheckedCGWindowListBox(entries: entries)
    }

    private func extractWindowCandidates(
        from windows: [SCWindow],
        displays: [DisplayDescriptor],
        excludingWindowIDs: Set<CGWindowID>,
        preFetchedCGWindowList: [[String: Any]]? = nil
    ) -> [WindowCandidate] {
        let excludedUInt32 = Set(excludingWindowIDs.map { UInt32($0) })
        let scByID: [CGWindowID: SCWindow] = Dictionary(
            windows.map { ($0.windowID, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // Prefer WindowServer's authoritative front-to-back CGWindowList (which includes `kCGWindowAlpha`,
        // exact compositing Z-order, popovers, context menus, Dock, and Menu Bar) enriched with SCWindow metadata.
        let resolvedCGList = preFetchedCGWindowList
            ?? (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
        if let cgList = resolvedCGList,
           !cgList.isEmpty {
            var result: [WindowCandidate] = []
            result.reserveCapacity(cgList.count)
            var seenIDs: Set<CGWindowID> = []
            var zIndex = 0

            for entry in cgList {
                guard let idNum = entry[kCGWindowNumber as String] as? NSNumber else { continue }
                let wid = CGWindowID(idNum.uint32Value)
                guard seenIDs.insert(wid).inserted else { continue }

                guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                      let cgBounds = CGRect(dictionaryRepresentation: boundsDict) else {
                    continue
                }

                let scWin = scByID[wid]
                let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber).map { pid_t($0.int32Value) }
                    ?? scWin?.owningApplication?.processID
                    ?? 0
                let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue
                    ?? scWin.map { Int($0.windowLayer) }
                    ?? 0
                let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
                let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue
                    ?? scWin?.isOnScreen
                    ?? true
                let ownerName = (entry[kCGWindowOwnerName as String] as? String)
                    ?? scWin?.owningApplication?.applicationName
                    ?? ""
                let rawTitle = (entry[kCGWindowName as String] as? String) ?? ""
                let title = rawTitle.isEmpty ? (scWin?.title ?? "") : rawTitle
                let bundleID = scWin?.owningApplication?.bundleIdentifier ?? ""

                let globalRect = DisplayGlobalRect(
                    x: Double(cgBounds.origin.x),
                    y: Double(cgBounds.origin.y),
                    width: Double(cgBounds.size.width),
                    height: Double(cgBounds.size.height)
                )
                let meta = RawWindowMetadata(
                    windowID: UInt32(wid),
                    ownerPID: Int32(ownerPID),
                    bundleID: bundleID,
                    ownerName: ownerName,
                    title: title,
                    globalRect: globalRect,
                    windowLayer: layer,
                    alpha: alpha,
                    isOnScreen: isOnScreen
                )
                guard WindowCandidateFilter.shouldInclude(
                    meta,
                    ownPID: Int32(ownPID),
                    excludedWindowIDs: excludedUInt32,
                    displays: displays
                ) else {
                    continue
                }

                result.append(
                    WindowCandidate(
                        windowID: wid,
                        ownerPID: ownerPID,
                        ownerName: ownerName,
                        title: title,
                        globalRect: globalRect,
                        zOrder: zIndex,
                        windowLayer: layer
                    )
                )
                zIndex += 1
            }

            if !result.isEmpty {
                return result
            }
        }

        // Graceful fallback to SCShareableContent windows if CGWindowListCopyWindowInfo is unavailable.
        var result: [WindowCandidate] = []
        result.reserveCapacity(windows.count)

        var zIndex = 0
        for window in windows {
            let frame = window.frame
            let ownerPID = window.owningApplication?.processID ?? 0
            let ownerName = window.owningApplication?.applicationName ?? ""
            let bundleID = window.owningApplication?.bundleIdentifier ?? ""
            let title = window.title ?? ""
            let layer = Int(window.windowLayer)
            let globalRect = DisplayGlobalRect(
                x: Double(frame.origin.x),
                y: Double(frame.origin.y),
                width: Double(frame.size.width),
                height: Double(frame.size.height)
            )
            let meta = RawWindowMetadata(
                windowID: UInt32(window.windowID),
                ownerPID: Int32(ownerPID),
                bundleID: bundleID,
                ownerName: ownerName,
                title: title,
                globalRect: globalRect,
                windowLayer: layer,
                alpha: 1.0,
                isOnScreen: window.isOnScreen
            )
            guard WindowCandidateFilter.shouldInclude(
                meta,
                ownPID: Int32(ownPID),
                excludedWindowIDs: excludedUInt32,
                displays: displays
            ) else {
                continue
            }

            result.append(
                WindowCandidate(
                    windowID: window.windowID,
                    ownerPID: ownerPID,
                    ownerName: ownerName,
                    title: title,
                    globalRect: globalRect,
                    zOrder: zIndex,
                    windowLayer: layer
                )
            )
            zIndex += 1
        }

        return result
    }

    // MARK: - Single-IPC Multi-Attribute Accessibility Helpers

    private func readAXProbeAttributes(
        from element: AXUIElement
    ) -> (rect: DisplayGlobalRect?, parent: AXUIElement?, role: String?) {
        var valuesRef: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(
            element,
            Self.probeAttributesCF,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &valuesRef
        )
        guard status == .success, let values = valuesRef as? [AnyObject], values.count >= 4 else {
            return (nil, nil, nil)
        }

        let rect = extractAXRect(posRef: values[0], sizeRef: values[1])
        let parent: AXUIElement? = (CFGetTypeID(values[2]) == AXUIElementGetTypeID())
            ? (values[2] as! AXUIElement)
            : nil
        let role = values[3] as? String
        return (rect, parent, role)
    }

    private func readAXPrescanAttributes(
        from element: AXUIElement
    ) -> (rect: DisplayGlobalRect?, children: [AXUIElement], role: String?) {
        var valuesRef: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(
            element,
            Self.prescanAttributesCF,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &valuesRef
        )
        guard status == .success, let values = valuesRef as? [AnyObject], values.count >= 5 else {
            return (nil, [], nil)
        }

        let rect = extractAXRect(posRef: values[0], sizeRef: values[1])
        let visibleChildren = extractAXElements(from: values[2]) ?? []
        let children = !visibleChildren.isEmpty ? visibleChildren : (extractAXElements(from: values[3]) ?? [])
        let role = values[4] as? String
        return (rect, children, role)
    }

    private func extractAXRect(posRef: AnyObject, sizeRef: AnyObject) -> DisplayGlobalRect? {
        guard CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        let axPos = posRef as! AXValue
        let axSize = sizeRef as! AXValue
        guard AXValueGetType(axPos) == .cgPoint,
              AXValueGetType(axSize) == .cgSize else {
            return nil
        }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(axPos, .cgPoint, &position),
              AXValueGetValue(axSize, .cgSize, &size) else {
            return nil
        }
        guard position.x.isFinite,
              position.y.isFinite,
              size.width.isFinite,
              size.height.isFinite,
              size.width >= 4,
              size.height >= 4 else {
            return nil
        }
        return DisplayGlobalRect(
            x: Double(position.x),
            y: Double(position.y),
            width: Double(size.width),
            height: Double(size.height)
        )
    }

    private func extractAXElements(from value: Any?) -> [AXUIElement]? {
        guard let rawArray = value as? [AnyObject], !rawArray.isEmpty else {
            return nil
        }
        let targetTypeID = AXUIElementGetTypeID()
        var elements: [AXUIElement] = []
        elements.reserveCapacity(rawArray.count)
        for item in rawArray {
            if CFGetTypeID(item) == targetTypeID {
                elements.append(item as! AXUIElement)
            }
        }
        return elements.isEmpty ? nil : elements
    }

    private func buildCoreGraphicsDisplayLayout(mainDisplayID: CGDirectDisplayID) -> DisplayLayoutSnapshot {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return DisplayLayoutSnapshot(displays: [])
        }
        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &activeIDs, &displayCount) == .success else {
            return DisplayLayoutSnapshot(displays: [])
        }

        let mainBounds = CGDisplayBounds(mainDisplayID)
        let primaryHeight = Double(mainBounds.height)

        var descriptors: [DisplayDescriptor] = []
        descriptors.reserveCapacity(Int(displayCount))

        for displayID in activeIDs.prefix(Int(displayCount)) {
            let bounds = CGDisplayBounds(displayID)
            let scale = detectCGDisplayScale(displayID: displayID, bounds: bounds)
            let globalFrame = DisplayGlobalRect(
                x: Double(bounds.origin.x),
                y: Double(bounds.origin.y),
                width: Double(bounds.size.width),
                height: Double(bounds.size.height)
            )
            let appKitFrame = AppKitRect(
                x: globalFrame.x,
                y: primaryHeight - (globalFrame.y + globalFrame.height),
                width: globalFrame.width,
                height: globalFrame.height
            )
            descriptors.append(
                DisplayDescriptor(
                    id: displayID,
                    isPrimary: displayID == mainDisplayID,
                    appKitFrame: appKitFrame,
                    globalFrame: globalFrame,
                    scaleFactor: scale
                )
            )
        }

        descriptors.sort { lhs, rhs in
            if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
            return lhs.id < rhs.id
        }
        return DisplayLayoutSnapshot(displays: descriptors)
    }

    private func synthesizeDescriptor(
        for scDisplay: SCDisplay,
        mainDisplayID: CGDirectDisplayID,
        primaryHeight: Double
    ) -> DisplayDescriptor {
        let bounds = CGDisplayBounds(scDisplay.displayID)
        let globalFrame = DisplayGlobalRect(
            x: Double(bounds.origin.x),
            y: Double(bounds.origin.y),
            width: bounds.size.width > 0 ? Double(bounds.size.width) : Double(scDisplay.width),
            height: bounds.size.height > 0 ? Double(bounds.size.height) : Double(scDisplay.height)
        )
        let appKitFrame = AppKitRect(
            x: globalFrame.x,
            y: primaryHeight - (globalFrame.y + globalFrame.height),
            width: globalFrame.width,
            height: globalFrame.height
        )
        let scale = detectCGDisplayScale(displayID: scDisplay.displayID, bounds: bounds)
        return DisplayDescriptor(
            id: scDisplay.displayID,
            isPrimary: scDisplay.displayID == mainDisplayID,
            appKitFrame: appKitFrame,
            globalFrame: globalFrame,
            scaleFactor: scale
        )
    }

    private func detectCGDisplayScale(displayID: CGDirectDisplayID, bounds: CGRect) -> Double {
        if let mode = CGDisplayCopyDisplayMode(displayID), bounds.width > 0 {
            let ratio = Double(mode.pixelWidth) / Double(bounds.width)
            if ratio >= 1.0 && ratio.isFinite {
                return (ratio * 2.0).rounded() / 2.0
            }
        }
        return 1.0
    }
}
