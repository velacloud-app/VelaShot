import Foundation

/// Lightweight window metadata used by `WindowCandidateFilter` to rank and prune raw
/// CoreGraphics / ScreenCaptureKit window entries in pure Swift.
public struct RawWindowMetadata: Equatable, Sendable {
    public let windowID: UInt32
    public let ownerPID: Int32
    public let bundleID: String
    public let ownerName: String
    public let title: String
    public let globalRect: DisplayGlobalRect
    public let windowLayer: Int
    public let alpha: Double
    public let isOnScreen: Bool

    public init(
        windowID: UInt32,
        ownerPID: Int32,
        bundleID: String,
        ownerName: String,
        title: String,
        globalRect: DisplayGlobalRect,
        windowLayer: Int,
        alpha: Double,
        isOnScreen: Bool
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.bundleID = bundleID
        self.ownerName = ownerName
        self.title = title
        self.globalRect = globalRect
        self.windowLayer = windowLayer
        self.alpha = alpha
        self.isOnScreen = isOnScreen
    }
}

/// Pure-Swift filter policy that removes invisible ghost overlays, desktop layers,
/// screen shields, and full-screen system backdrops while preserving real windows,
/// floating panels, popovers, menus, Dock, and Menu Bar items.
public enum WindowCandidateFilter {
    /// Minimum alpha required for a window to be considered visually interactive/hoverable.
    public static let minimumAlpha: Double = 0.015
    /// Minimum logical width and height for a hoverable window candidate.
    public static let minimumExtent: Double = 16.0
    /// Upper exclusive window-layer bound (`< 1000` retains floating panels, Dock, Menu Bar,
    /// Status popovers, and context/popup menus at layer 101 while excluding screen shields/cursors).
    public static let maximumExclusiveLayer: Int = 1000

    /// System bundle IDs that never represent user-capturable application windows.
    public static let alwaysIgnoredBundleIDs: Set<String> = [
        "com.apple.WindowServer",
        "com.apple.WindowManager",
        "com.apple.wallpaper.agent",
        "com.apple.TextInputMenuAgent",
        "com.apple.TextInputSwitcher",
        "com.apple.CursorUIViewService",
        "com.apple.screencaptureui"
    ]

    /// System bundle IDs that host legitimate small popovers/bars (Dock, Control Center,
    /// Notification banners, Spotlight) alongside invisible full-screen empty-titled backdrops.
    public static let fullScreenBackdropBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
        "com.apple.SystemUIServer"
    ]

    /// Owner process names that act as invisible full-screen backdrops when untitled.
    public static let fullScreenBackdropOwnerNames: Set<String> = [
        "Window Server",
        "WindowManager",
        "Dock",
        "Finder",
        "Wallpaper",
        "Control Center",
        "Notification Center",
        "Spotlight",
        "SystemUIServer"
    ]

    /// Returns `true` when `window` should be included in the front-to-back hover candidate list.
    public static func shouldInclude(
        _ window: RawWindowMetadata,
        ownPID: Int32,
        excludedWindowIDs: Set<UInt32>,
        displays: [DisplayDescriptor]
    ) -> Bool {
        guard window.isOnScreen else { return false }
        guard !excludedWindowIDs.contains(window.windowID) else { return false }
        if ownPID > 0 && window.ownerPID == ownPID {
            return false
        }
        guard window.alpha.isFinite, window.alpha >= minimumAlpha else {
            return false
        }
        guard window.windowLayer >= 0, window.windowLayer < maximumExclusiveLayer else {
            return false
        }

        let rect = window.globalRect.standardized
        guard rect.x.isFinite, rect.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width >= minimumExtent, rect.height >= minimumExtent else {
            return false
        }

        if alwaysIgnoredBundleIDs.contains(window.bundleID) {
            return false
        }

        // Reject untitled full-display backdrop windows owned by macOS shell services
        // (e.g. Finder desktop icon backdrop, Dock Mission Control backdrop, Spotlight/Control Center shields)
        // while keeping visible non-fullscreen bars, banners, and popovers.
        let trimmedTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFullScreenBackdropCandidate =
            fullScreenBackdropBundleIDs.contains(window.bundleID)
            || fullScreenBackdropOwnerNames.contains(window.ownerName)
        if isFullScreenBackdropCandidate && trimmedTitle.isEmpty {
            let coversEntireDisplay = displays.contains { d in
                let df = d.globalFrame.standardized
                return abs(rect.x - df.x) <= 2.5
                    && abs(rect.y - df.y) <= 2.5
                    && abs(rect.width - df.width) <= 2.5
                    && abs(rect.height - df.height) <= 2.5
            }
            if coversEntireDisplay {
                return false
            }
            // Reject invisible full-height thin Dock/shell edge strips (`< 24pt` wide or tall spanning display).
            if window.bundleID == "com.apple.dock" || window.ownerName == "Dock" {
                let isEmptyEdgeStrip = displays.contains { d in
                    (abs(rect.width - d.globalFrame.width) <= 2.5 && rect.height < 24)
                    || (abs(rect.height - d.globalFrame.height) <= 2.5 && rect.width < 24)
                }
                if isEmptyEdgeStrip {
                    return false
                }
            }
        }

        // Window must actually overlap at least one online display with meaningful area.
        if !displays.isEmpty {
            let overlapsDisplay = displays.contains { d in
                let inter = rect.rawRect.intersection(d.globalFrame.rawRect)
                return inter.width >= 4.0 && inter.height >= 4.0
            }
            if !overlapsDisplay {
                return false
            }
        }

        return true
    }
}

/// Display-local indexed window entry kept in strict front-to-back `zOrder`.
public struct HoverWindowEntry: Equatable, Sendable {
    public let windowID: UInt32
    public let ownerPID: Int32
    public let ownerName: String
    public let localRect: Rect2D
    public let windowLayer: Int
    public let zOrder: Int
    public let isUnclippedInDisplay: Bool

    public init(
        windowID: UInt32,
        ownerPID: Int32,
        ownerName: String,
        localRect: Rect2D,
        windowLayer: Int = 0,
        zOrder: Int = 0,
        isUnclippedInDisplay: Bool = true
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.localRect = localRect.standardized
        self.windowLayer = windowLayer
        self.zOrder = zOrder
        self.isUnclippedInDisplay = isUnclippedInDisplay
    }

    public var isStandardWindow: Bool {
        windowLayer == 0
    }
}

/// Classification of the currently highlighted hover layer.
public enum HoverTargetKind: Equatable, Sendable {
    /// Accessibility UI sub-element (button, toolbar, sidebar, card, pane, etc.).
    case uiElement
    /// Top-level window, sheet, popover, menu, or system bar.
    case window
    /// Full display fallback when hovering over empty desktop wallpaper or cycling past the window.
    case fullDisplay
}

/// Single layer inside a nested hover hierarchy stack at a cursor point.
public struct HoverLayer: Equatable, Sendable {
    public let rect: Rect2D
    public let kind: HoverTargetKind
    public let windowID: UInt32?

    public init(rect: Rect2D, kind: HoverTargetKind, windowID: UInt32?) {
        self.rect = rect.standardized
        self.kind = kind
        self.windowID = windowID
    }
}

/// Resolved hover state at a display-local cursor coordinate, including the full
/// nested hierarchy stack (`deepest -> parent -> ... -> window -> fullDisplay`) for `Tab` cycling.
public struct HoverResolution: Equatable, Sendable {
    public let stack: [HoverLayer]
    public let activeIndex: Int
    public let ownerWindow: HoverWindowEntry?

    public init(stack: [HoverLayer], activeIndex: Int, ownerWindow: HoverWindowEntry?) {
        self.stack = stack
        if stack.isEmpty {
            self.activeIndex = 0
        } else {
            self.activeIndex = max(0, min(stack.count - 1, activeIndex))
        }
        self.ownerWindow = ownerWindow
    }

    public var activeLayer: HoverLayer? {
        guard !stack.isEmpty, activeIndex >= 0, activeIndex < stack.count else { return nil }
        return stack[activeIndex]
    }

    public var activeRect: Rect2D? {
        activeLayer?.rect
    }

    public var activeKind: HoverTargetKind {
        activeLayer?.kind ?? .fullDisplay
    }

    /// Recommended subtle visual corner radius for the GPU hover frame & cutout.
    public var visualCornerRadius: Double {
        guard let layer = activeLayer else { return 0 }
        switch layer.kind {
        case .fullDisplay:
            return 0
        case .window:
            guard let win = ownerWindow, win.isStandardWindow, win.isUnclippedInDisplay else {
                return 3.0
            }
            return 6.0
        case .uiElement:
            return min(3.0, min(layer.rect.width, layer.rect.height) * 0.15)
        }
    }
}

/// Fast per-display spatial index of frozen on-screen windows and cached Accessibility
/// sub-elements. Provides microsecond synchronous hit-testing, deduplicated hierarchy
/// stacks for `Tab` / `⇧Tab` layer cycling, and quantized probe-cell memoization.
public struct HoverTargetIndex: Sendable {
    public struct ProbeCell: Hashable, Sendable {
        public let windowID: UInt32
        public let cellX: Int
        public let cellY: Int

        public init(windowID: UInt32, cellX: Int, cellY: Int) {
            self.windowID = windowID
            self.cellX = cellX
            self.cellY = cellY
        }
    }

    public static let minimumElementExtent: Double = 8.0
    public static let duplicateEdgeTolerance: Double = 2.0
    public static let maxElementsPerWindow: Int = 512
    public static let probeCellSize: Double = 8.0

    private struct RectBucketKey: Hashable, Sendable {
        let x: Int
        let y: Int
        let r: Int
        let b: Int
    }

    private static let dedupBucketSize: Double = 8.0

    public let displayBounds: Rect2D
    public let windows: [HoverWindowEntry]

    private var elementsByWindowID: [UInt32: [Rect2D]] = [:]
    private var dedupBucketsByWindowID: [UInt32: [RectBucketKey: [Rect2D]]] = [:]
    private var prescannedWindowIDs: Set<UInt32> = []
    private var probedCells: Set<ProbeCell> = []

    public init(displayBounds: Rect2D, windows: [HoverWindowEntry]) {
        self.displayBounds = displayBounds.standardized
        self.windows = windows.sorted(by: { $0.zOrder < $1.zOrder })
    }

    /// Returns the frontmost window covering `point`, if any.
    public func topmostWindow(at point: Point2D) -> HoverWindowEntry? {
        windows.first(where: { $0.localRect.contains(point) })
    }

    /// Returns the window entry matching `windowID`.
    public func window(id: UInt32) -> HoverWindowEntry? {
        windows.first(where: { $0.windowID == id })
    }

    /// Whether a shallow AX pre-scan has already been scheduled/completed for `windowID`.
    public func isWindowPrescanned(_ windowID: UInt32) -> Bool {
        prescannedWindowIDs.contains(windowID)
    }

    public mutating func markWindowPrescanned(_ windowID: UInt32) {
        prescannedWindowIDs.insert(windowID)
    }

    /// Computes a quantized spatial probe cell for memoizing point AX IPC queries.
    public func probeCell(for point: Point2D, windowID: UInt32) -> ProbeCell {
        ProbeCell(
            windowID: windowID,
            cellX: Int((point.x / Self.probeCellSize).rounded(.down)),
            cellY: Int((point.y / Self.probeCellSize).rounded(.down))
        )
    }

    /// Returns `true` if `point` inside `windowID` has already been probed by an AX leaf query.
    public func hasProbed(point: Point2D, windowID: UInt32) -> Bool {
        probedCells.contains(probeCell(for: point, windowID: windowID))
    }

    /// Records that `point` inside `windowID` has been probed.
    public mutating func markProbed(point: Point2D, windowID: UInt32) {
        if probedCells.count >= 4096 {
            probedCells.removeAll(keepingCapacity: true)
        }
        probedCells.insert(probeCell(for: point, windowID: windowID))
    }

    /// Clips, filters, and inserts newly discovered AX sub-element rects for `windowID`.
    /// Returns the number of net new distinct elements inserted.
    @discardableResult
    public mutating func insertElements(_ rects: [Rect2D], forWindowID windowID: UInt32) -> Int {
        guard !rects.isEmpty, let win = window(id: windowID) else { return 0 }
        let clipBounds = win.localRect.intersection(displayBounds)
        guard !clipBounds.isEmpty else { return 0 }

        var existing = elementsByWindowID[windowID] ?? []
        var buckets = dedupBucketsByWindowID[windowID] ?? [:]
        var inserted = 0

        for raw in rects {
            let clipped = raw.standardized.intersection(clipBounds)
            guard clipped.x.isFinite, clipped.y.isFinite,
                  clipped.width.isFinite, clipped.height.isFinite,
                  clipped.width >= Self.minimumElementExtent,
                  clipped.height >= Self.minimumElementExtent else {
                continue
            }
            // Skip elements practically identical to the owning window itself.
            if Self.rectsNearlyEqual(clipped, clipBounds, tolerance: Self.duplicateEdgeTolerance) {
                continue
            }
            // O(1) expected quantized spatial-hash deduplication against already cached elements.
            if Self.containsNearDuplicate(clipped, in: buckets) {
                continue
            }

            if existing.count >= Self.maxElementsPerWindow {
                // Keep smaller, more specific elements when hitting the cap by replacing the largest if smaller.
                if let largestIdx = existing.indices.max(by: { Self.area(existing[$0]) < Self.area(existing[$1]) }),
                   Self.area(clipped) < Self.area(existing[largestIdx]) {
                    let evicted = existing[largestIdx]
                    Self.removeFromBuckets(evicted, in: &buckets)
                    existing[largestIdx] = clipped
                    Self.insertIntoBuckets(clipped, in: &buckets)
                    inserted += 1
                }
            } else {
                existing.append(clipped)
                Self.insertIntoBuckets(clipped, in: &buckets)
                inserted += 1
            }
        }

        if inserted > 0 {
            // Maintain ascending area order so hit-test scanning yields smallest elements first.
            existing.sort { lhs, rhs in
                let aL = Self.area(lhs)
                let aR = Self.area(rhs)
                if abs(aL - aR) > 1.0 { return aL < aR }
                if abs(lhs.x - rhs.x) > 0.5 { return lhs.x < rhs.x }
                return lhs.y < rhs.y
            }
            elementsByWindowID[windowID] = existing
            dedupBucketsByWindowID[windowID] = buckets
        }
        return inserted
    }

    /// Resolves the ordered nested hierarchy stack `[deepestElement, ..., window, fullDisplay]`
    /// containing `point`, and selects `depthOffset` (clamped cleanly to stack bounds).
    public func resolve(
        at point: Point2D,
        includeSubElements: Bool = true,
        depthOffset: Int = 0
    ) -> HoverResolution {
        guard !displayBounds.isEmpty else {
            return HoverResolution(stack: [], activeIndex: 0, ownerWindow: nil)
        }

        guard let owner = topmostWindow(at: point) else {
            let fullLayer = HoverLayer(rect: displayBounds, kind: .fullDisplay, windowID: nil)
            return HoverResolution(stack: [fullLayer], activeIndex: 0, ownerWindow: nil)
        }

        var stack: [HoverLayer] = []

        if includeSubElements, let cached = elementsByWindowID[owner.windowID], !cached.isEmpty {
            let winArea = Self.area(owner.localRect)
            var lastAccepted: Rect2D?
            for candidate in cached {
                guard candidate.contains(point) else { continue }
                let candArea = Self.area(candidate)
                // Ignore near-window wrappers (`>= 98.5%` of window area) when edge delta is tiny.
                if winArea > 0 && candArea >= winArea * 0.985 &&
                    Self.rectsNearlyEqual(candidate, owner.localRect, tolerance: 3.0) {
                    continue
                }
                if let prev = lastAccepted {
                    // Require meaningful expansion from previous hierarchy layer so `Tab` feels crisp.
                    let prevArea = Self.area(prev)
                    let edgeDelta = Self.maxEdgeDelta(prev, candidate)
                    if edgeDelta <= 3.0 || (prevArea > 0 && candArea < prevArea * 1.06 && edgeDelta < 8.0) {
                        continue
                    }
                    // Ensure monotonic containment (prefer true ancestor containers over unrelated narrower strips).
                    if !Self.approximatelyContains(outer: candidate, inner: prev, tolerance: 4.0) {
                        continue
                    }
                }
                stack.append(HoverLayer(rect: candidate, kind: .uiElement, windowID: owner.windowID))
                lastAccepted = candidate
            }
        }

        let winRect = owner.localRect.intersection(displayBounds)
        if !winRect.isEmpty {
            stack.append(HoverLayer(rect: winRect, kind: .window, windowID: owner.windowID))
        }

        // Append full display as the top-most layer unless the window itself already fills the entire display.
        if !Self.rectsNearlyEqual(winRect, displayBounds, tolerance: 3.0) {
            stack.append(HoverLayer(rect: displayBounds, kind: .fullDisplay, windowID: nil))
        }

        let safeIndex = stack.isEmpty ? 0 : max(0, min(stack.count - 1, depthOffset))
        return HoverResolution(stack: stack, activeIndex: safeIndex, ownerWindow: owner)
    }

    /// Number of cached sub-element rects currently indexed for `windowID`.
    public func cachedElementCount(forWindowID windowID: UInt32) -> Int {
        elementsByWindowID[windowID]?.count ?? 0
    }

    @inline(__always)
    private static func bucketCoord(_ value: Double) -> Int {
        Int(floor(value / dedupBucketSize))
    }

    @inline(__always)
    private static func bucketKey(for rect: Rect2D) -> RectBucketKey {
        RectBucketKey(
            x: bucketCoord(rect.minX),
            y: bucketCoord(rect.minY),
            r: bucketCoord(rect.maxX),
            b: bucketCoord(rect.maxY)
        )
    }

    private static func insertIntoBuckets(_ rect: Rect2D, in buckets: inout [RectBucketKey: [Rect2D]]) {
        buckets[bucketKey(for: rect), default: []].append(rect)
    }

    private static func removeFromBuckets(_ rect: Rect2D, in buckets: inout [RectBucketKey: [Rect2D]]) {
        let key = bucketKey(for: rect)
        guard var list = buckets[key], let idx = list.firstIndex(of: rect) else { return }
        list.remove(at: idx)
        if list.isEmpty {
            buckets.removeValue(forKey: key)
        } else {
            buckets[key] = list
        }
    }

    /// Checks only the quantized spatial buckets within `±duplicateEdgeTolerance` of all four edges.
    /// Because `2 * duplicateEdgeTolerance = 4.0 < dedupBucketSize = 8.0`, each axis spans at most
    /// 2 buckets (average ~1.5 per axis), guaranteeing exact `duplicateEdgeTolerance` semantics in O(1) expected time.
    private static func containsNearDuplicate(
        _ rect: Rect2D,
        in buckets: [RectBucketKey: [Rect2D]]
    ) -> Bool {
        guard !buckets.isEmpty else { return false }
        let pad = duplicateEdgeTolerance + 1e-6
        let xLo = bucketCoord(rect.minX - pad)
        let xHi = bucketCoord(rect.minX + pad)
        let yLo = bucketCoord(rect.minY - pad)
        let yHi = bucketCoord(rect.minY + pad)
        let rLo = bucketCoord(rect.maxX - pad)
        let rHi = bucketCoord(rect.maxX + pad)
        let bLo = bucketCoord(rect.maxY - pad)
        let bHi = bucketCoord(rect.maxY + pad)

        for bx in xLo...xHi {
            for by in yLo...yHi {
                for br in rLo...rHi {
                    for bb in bLo...bHi {
                        if let candidates = buckets[RectBucketKey(x: bx, y: by, r: br, b: bb)] {
                            for existing in candidates {
                                if rectsNearlyEqual(existing, rect, tolerance: duplicateEdgeTolerance) {
                                    return true
                                }
                            }
                        }
                    }
                }
            }
        }
        return false
    }

    @inline(__always)
    private static func area(_ r: Rect2D) -> Double {
        max(0, r.width) * max(0, r.height)
    }

    @inline(__always)
    public static func rectsNearlyEqual(_ a: Rect2D, _ b: Rect2D, tolerance: Double) -> Bool {
        abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.maxX - b.maxX) <= tolerance
            && abs(a.maxY - b.maxY) <= tolerance
    }

    @inline(__always)
    private static func maxEdgeDelta(_ a: Rect2D, _ b: Rect2D) -> Double {
        max(
            max(abs(a.minX - b.minX), abs(a.minY - b.minY)),
            max(abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
        )
    }

    @inline(__always)
    private static func approximatelyContains(outer: Rect2D, inner: Rect2D, tolerance: Double) -> Bool {
        outer.minX <= inner.minX + tolerance
            && outer.minY <= inner.minY + tolerance
            && outer.maxX >= inner.maxX - tolerance
            && outer.maxY >= inner.maxY - tolerance
    }
}

/// Frame-rate-independent exponential ease-out interpolator driving smooth, zero-overshoot,
/// ultra-snappy 60Hz/120Hz hover highlight gliding (Snipaste-grade agility).
public struct HoverFrameGlide: Equatable, Sendable {
    /// Time constant in seconds (~22ms: reaches >50% on frame 1 at 60Hz, >95% in ~66ms, snaps <0.35pt).
    public var timeConstantSeconds: Double
    /// Edge convergence epsilon in logical points.
    public var settleEpsilon: Double

    public private(set) var currentRect: Rect2D?
    public private(set) var targetRect: Rect2D?
    public private(set) var currentCornerRadius: Double = 0
    public private(set) var targetCornerRadius: Double = 0

    public init(timeConstantSeconds: Double = 0.022, settleEpsilon: Double = 0.35) {
        self.timeConstantSeconds = max(0.005, timeConstantSeconds)
        self.settleEpsilon = max(0.05, settleEpsilon)
    }

    /// Whether the glide needs additional display-link ticks to finish settling on `targetRect`.
    public var isAnimating: Bool {
        guard let cur = currentRect, let tgt = targetRect else { return false }
        return !isSettled(current: cur, target: tgt)
            || abs(currentCornerRadius - targetCornerRadius) > 0.05
    }

    /// Updates the target hover rect. When `immediate` is `true` or no prior rect exists,
    /// snaps cleanly without flying in from an empty origin.
    public mutating func setTarget(
        _ rect: Rect2D?,
        cornerRadius: Double = 0,
        immediate: Bool = false
    ) {
        let clampedRadius = max(0, cornerRadius)
        guard let next = rect?.standardized, !next.isEmpty else {
            currentRect = nil
            targetRect = nil
            currentCornerRadius = 0
            targetCornerRadius = 0
            return
        }

        targetRect = next
        targetCornerRadius = clampedRadius

        if immediate || currentRect == nil {
            currentRect = next
            currentCornerRadius = clampedRadius
        }
    }

    /// Snaps `currentRect` immediately onto `targetRect` (e.g. when clicking or starting drag).
    public mutating func snapToTarget() {
        currentRect = targetRect
        currentCornerRadius = targetCornerRadius
    }

    /// Clears all state cleanly.
    public mutating func reset() {
        currentRect = nil
        targetRect = nil
        currentCornerRadius = 0
        targetCornerRadius = 0
    }

    /// Advances the glide by `deltaSeconds` (clamped safely to `[0.001, 0.05]`).
    /// Returns `true` if `currentRect` or `currentCornerRadius` changed on this tick.
    @discardableResult
    public mutating func step(deltaSeconds: Double) -> Bool {
        guard let cur = currentRect, let tgt = targetRect else { return false }
        if !isAnimating {
            return false
        }

        let dt = min(0.05, max(0.001, deltaSeconds))
        let alpha = 1.0 - exp(-dt / timeConstantSeconds)

        let nextMinX = cur.minX + (tgt.minX - cur.minX) * alpha
        let nextMinY = cur.minY + (tgt.minY - cur.minY) * alpha
        let nextMaxX = cur.maxX + (tgt.maxX - cur.maxX) * alpha
        let nextMaxY = cur.maxY + (tgt.maxY - cur.maxY) * alpha
        let nextRect = Rect2D(
            x: nextMinX,
            y: nextMinY,
            width: max(0, nextMaxX - nextMinX),
            height: max(0, nextMaxY - nextMinY)
        )
        let nextRadius = currentCornerRadius + (targetCornerRadius - currentCornerRadius) * alpha

        if isSettled(current: nextRect, target: tgt) && abs(nextRadius - targetCornerRadius) <= 0.1 {
            currentRect = tgt
            currentCornerRadius = targetCornerRadius
        } else {
            currentRect = nextRect
            currentCornerRadius = nextRadius
        }
        return true
    }

    @inline(__always)
    private func isSettled(current: Rect2D, target: Rect2D) -> Bool {
        abs(current.minX - target.minX) <= settleEpsilon
            && abs(current.minY - target.minY) <= settleEpsilon
            && abs(current.maxX - target.maxX) <= settleEpsilon
            && abs(current.maxY - target.maxY) <= settleEpsilon
    }
}
