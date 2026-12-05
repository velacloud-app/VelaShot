import Foundation

/// Rectangle in AppKit logical point coordinates (origin at bottom-left of primary display, +Y upward).
public struct AppKitRect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: Rect2D) {
        self.x = rect.x
        self.y = rect.y
        self.width = rect.width
        self.height = rect.height
    }

    public static let zero = AppKitRect(x: 0, y: 0, width: 0, height: 0)

    public var rawRect: Rect2D {
        Rect2D(x: x, y: y, width: width, height: height)
    }

    public var minX: Double { min(x, x + width) }
    public var maxX: Double { max(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxY: Double { max(y, y + height) }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public var standardized: AppKitRect {
        AppKitRect(rawRect.standardized)
    }
}

/// Rectangle in global display logical point coordinates (origin at top-left of primary display, +Y downward).
/// Matches CGDisplay, SCDisplay, CGWindow, AXUIElement, and PinItemMetadata.sourceGlobalRect.
public struct DisplayGlobalRect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: Rect2D) {
        self.x = rect.x
        self.y = rect.y
        self.width = rect.width
        self.height = rect.height
    }

    public static let zero = DisplayGlobalRect(x: 0, y: 0, width: 0, height: 0)

    public var rawRect: Rect2D {
        Rect2D(x: x, y: y, width: width, height: height)
    }

    public var minX: Double { min(x, x + width) }
    public var maxX: Double { max(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxY: Double { max(y, y + height) }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public var standardized: DisplayGlobalRect {
        DisplayGlobalRect(rawRect.standardized)
    }
}

/// Rectangle in display-local physical pixel coordinates (top-left origin, +Y downward).
public struct PixelRect: Codable, Equatable, Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int
    public var displayID: UInt32
    public var scaleFactor: Double

    public init(
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        displayID: UInt32 = 0,
        scaleFactor: Double = 1.0
    ) {
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
        self.displayID = displayID
        self.scaleFactor = scaleFactor > 0 ? scaleFactor : 1.0
    }

    public static let zero = PixelRect(x: 0, y: 0, width: 0, height: 0)

    public var minX: Int { x }
    public var maxX: Int { x + width }
    public var minY: Int { y }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    /// Logical rectangle in display-local top-left coordinates.
    public var logicalRect: Rect2D {
        Rect2D(
            x: Double(x) / scaleFactor,
            y: Double(y) / scaleFactor,
            width: Double(width) / scaleFactor,
            height: Double(height) / scaleFactor
        )
    }

    /// Clamps this pixel rectangle cleanly to `[0, maxWidth) x [0, maxHeight)`.
    public func clamped(toWidth maxWidth: Int, height maxHeight: Int) -> PixelRect {
        let safeMaxW = max(0, maxWidth)
        let safeMaxH = max(0, maxHeight)
        let x1 = max(0, min(x, safeMaxW))
        let y1 = max(0, min(y, safeMaxH))
        let x2 = max(x1, min(x + width, safeMaxW))
        let y2 = max(y1, min(y + height, safeMaxH))
        return PixelRect(
            x: x1,
            y: y1,
            width: x2 - x1,
            height: y2 - y1,
            displayID: displayID,
            scaleFactor: scaleFactor
        )
    }
}

/// Geometry metadata for a single display in a multi-display topology.
public struct DisplayDescriptor: Codable, Equatable, Hashable, Sendable {
    public let id: UInt32
    public let isPrimary: Bool
    public let appKitFrame: AppKitRect
    public let globalFrame: DisplayGlobalRect
    public let scaleFactor: Double

    public init(
        id: UInt32,
        isPrimary: Bool,
        appKitFrame: AppKitRect,
        globalFrame: DisplayGlobalRect,
        scaleFactor: Double
    ) {
        self.id = id
        self.isPrimary = isPrimary
        self.appKitFrame = appKitFrame.standardized
        self.globalFrame = globalFrame.standardized
        self.scaleFactor = scaleFactor > 0 ? scaleFactor : 1.0
    }

    /// Convenience initializer deriving `globalFrame` from `appKitFrame` and primary display height.
    public init(
        id: UInt32,
        isPrimary: Bool,
        appKitFrame: AppKitRect,
        primaryHeight: Double,
        scaleFactor: Double
    ) {
        let std = appKitFrame.standardized
        let global = DisplayGlobalRect(
            x: std.x,
            y: primaryHeight - (std.y + std.height),
            width: std.width,
            height: std.height
        )
        self.init(
            id: id,
            isPrimary: isPrimary,
            appKitFrame: std,
            globalFrame: global,
            scaleFactor: scaleFactor
        )
    }

    public var pixelWidth: Int {
        max(0, Int((globalFrame.width * scaleFactor).rounded()))
    }

    public var pixelHeight: Int {
        max(0, Int((globalFrame.height * scaleFactor).rounded()))
    }
}

/// Immutable snapshot of online displays providing exact bidirectional coordinate conversions.
public struct DisplayLayoutSnapshot: Codable, Equatable, Hashable, Sendable {
    public let displays: [DisplayDescriptor]

    public init(displays: [DisplayDescriptor]) {
        self.displays = displays
    }

    public var primaryDisplay: DisplayDescriptor? {
        displays.first(where: \.isPrimary) ?? displays.first
    }

    public var primaryHeight: Double {
        primaryDisplay?.appKitFrame.height ?? primaryDisplay?.globalFrame.height ?? 0
    }

    public func display(id: UInt32) -> DisplayDescriptor? {
        displays.first(where: { $0.id == id })
    }

    /// Converts an AppKit logical rectangle (bottom-left origin) to global display logical coordinates (top-left origin).
    public func toGlobal(_ appKitRect: AppKitRect) -> DisplayGlobalRect {
        let r = appKitRect.standardized
        return DisplayGlobalRect(
            x: r.x,
            y: primaryHeight - (r.y + r.height),
            width: r.width,
            height: r.height
        )
    }

    /// Converts a global display logical rectangle (top-left origin) to AppKit logical coordinates (bottom-left origin).
    public func toAppKit(_ globalRect: DisplayGlobalRect) -> AppKitRect {
        let r = globalRect.standardized
        return AppKitRect(
            x: r.x,
            y: primaryHeight - (r.y + r.height),
            width: r.width,
            height: r.height
        )
    }

    /// Converts a point in AppKit logical coordinates to global display coordinates.
    public func toGlobalPoint(_ appKitPoint: Point2D) -> Point2D {
        Point2D(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
    }

    /// Converts a point in global display coordinates to AppKit logical coordinates.
    public func toAppKitPoint(_ globalPoint: Point2D) -> Point2D {
        Point2D(x: globalPoint.x, y: primaryHeight - globalPoint.y)
    }

    /// Projects and clamps a global logical rectangle into display-local physical pixels for `displayID`.
    /// Returns `nil` when `displayID` is unknown or the rectangle has no positive-area overlap with the display.
    public func toDisplayPixelRect(_ globalRect: DisplayGlobalRect, displayID: UInt32) -> PixelRect? {
        guard let target = display(id: displayID) else { return nil }
        let clipped = globalRect.standardized.rawRect.intersection(target.globalFrame.rawRect)
        guard !clipped.isEmpty else { return nil }

        let scale = target.scaleFactor
        let maxW = target.pixelWidth
        let maxH = target.pixelHeight

        let localMinX = clipped.minX - target.globalFrame.x
        let localMinY = clipped.minY - target.globalFrame.y
        let localMaxX = clipped.maxX - target.globalFrame.x
        let localMaxY = clipped.maxY - target.globalFrame.y

        let px1 = max(0, min(maxW, Int((localMinX * scale).rounded())))
        let py1 = max(0, min(maxH, Int((localMinY * scale).rounded())))
        let px2 = max(px1, min(maxW, Int((localMaxX * scale).rounded())))
        let py2 = max(py1, min(maxH, Int((localMaxY * scale).rounded())))

        let finalW = px2 - px1
        let finalH = py2 - py1
        guard finalW > 0, finalH > 0 else { return nil }

        return PixelRect(
            x: px1,
            y: py1,
            width: finalW,
            height: finalH,
            displayID: target.id,
            scaleFactor: scale
        )
    }

    /// Converts a display-local physical pixel rectangle back to global logical coordinates.
    public func toGlobalRect(_ pixelRect: PixelRect) -> DisplayGlobalRect? {
        guard let target = display(id: pixelRect.displayID) else { return nil }
        let clamped = pixelRect.clamped(toWidth: target.pixelWidth, height: target.pixelHeight)
        guard !clamped.isEmpty else { return nil }
        let scale = target.scaleFactor
        return DisplayGlobalRect(
            x: target.globalFrame.x + Double(clamped.x) / scale,
            y: target.globalFrame.y + Double(clamped.y) / scale,
            width: Double(clamped.width) / scale,
            height: Double(clamped.height) / scale
        )
    }

    /// Returns the display containing `globalPoint`.
    /// Prefers half-open `[min, max)` containment so points on shared display seams map deterministically,
    /// falling back to closed `[min, max]` containment for outer display edges.
    public func display(containing globalPoint: Point2D) -> DisplayDescriptor? {
        if let exact = displays.first(where: { d in
            let f = d.globalFrame
            return globalPoint.x >= f.minX && globalPoint.x < f.maxX &&
                globalPoint.y >= f.minY && globalPoint.y < f.maxY
        }) {
            return exact
        }
        return displays.first(where: { d in
            d.globalFrame.rawRect.contains(globalPoint)
        })
    }

    /// Returns the display having the largest intersection area with `globalRect`.
    public func primaryOverlapDisplay(for globalRect: DisplayGlobalRect) -> DisplayDescriptor? {
        let r = globalRect.standardized.rawRect
        var best: DisplayDescriptor?
        var bestArea: Double = 0
        for d in displays {
            let inter = r.intersection(d.globalFrame.rawRect)
            let area = inter.width * inter.height
            if area > bestArea {
                bestArea = area
                best = d
            }
        }
        return best
    }
}

/// Cardinal direction for 1px arrow-key nudging.
public enum NudgeDirection: String, CaseIterable, Equatable, Hashable, Sendable {
    case left
    case right
    case up
    case down
}

/// Edge identifier for keyboard-driven 1px selection edge resizing.
public enum SelectionEdge: String, CaseIterable, Equatable, Hashable, Sendable {
    case left
    case right
    case top
    case bottom
}

/// Pure-math selection snapping, modifier-key constraint, and 1px keyboard manipulation helpers.
public enum SelectionSnapper {
    /// Snaps a logical point to the nearest physical pixel boundary for `scaleFactor`.
    public static func snapPointToPixelGrid(_ point: Point2D, scaleFactor: Double = 1.0) -> Point2D {
        let scale = scaleFactor > 0 ? scaleFactor : 1.0
        return Point2D(
            x: (point.x * scale).rounded() / scale,
            y: (point.y * scale).rounded() / scale
        )
    }

    /// Snaps a logical rectangle's edges to the physical pixel grid for `scaleFactor`.
    public static func snapToPixelGrid(_ rect: Rect2D, scaleFactor: Double = 1.0) -> Rect2D {
        let r = rect.standardized
        let scale = scaleFactor > 0 ? scaleFactor : 1.0
        let x1 = (r.minX * scale).rounded() / scale
        let y1 = (r.minY * scale).rounded() / scale
        let x2 = (r.maxX * scale).rounded() / scale
        let y2 = (r.maxY * scale).rounded() / scale
        return Rect2D(x: x1, y: y1, width: max(0, x2 - x1), height: max(0, y2 - y1))
    }

    /// Computes a drag selection rectangle from `anchor` to `current` with optional:
    /// - `Shift` square lock (`lockSquare: true`) or custom `lockAspectRatio` (`width / height`),
    /// - `Alt` center-anchored growth (`centerAnchored: true`),
    /// - pixel-grid snapping (`scaleFactor`), and optional clamping to `bounds`.
    public static func dragRect(
        anchor: Point2D,
        current: Point2D,
        lockSquare: Bool = false,
        lockAspectRatio: Double? = nil,
        centerAnchored: Bool = false,
        scaleFactor: Double = 1.0,
        bounds: Rect2D? = nil
    ) -> Rect2D {
        let dx = current.x - anchor.x
        let dy = current.y - anchor.y
        let signX: Double = dx < 0 ? -1.0 : 1.0
        let signY: Double = dy < 0 ? -1.0 : 1.0

        var extentX = abs(dx)
        var extentY = abs(dy)

        let effectiveRatio: Double?
        if lockSquare {
            effectiveRatio = 1.0
        } else if let ratio = lockAspectRatio, ratio > 0 {
            effectiveRatio = ratio
        } else {
            effectiveRatio = nil
        }

        if let ratio = effectiveRatio {
            if extentX >= extentY * ratio {
                extentY = extentX / ratio
            } else {
                extentX = extentY * ratio
            }
        }

        let raw: Rect2D
        if centerAnchored {
            raw = Rect2D(
                x: anchor.x - extentX,
                y: anchor.y - extentY,
                width: extentX * 2.0,
                height: extentY * 2.0
            )
        } else {
            let endX = anchor.x + signX * extentX
            let endY = anchor.y + signY * extentY
            raw = Rect2D(
                x: min(anchor.x, endX),
                y: min(anchor.y, endY),
                width: extentX,
                height: extentY
            )
        }

        var snapped = snapToPixelGrid(raw, scaleFactor: scaleFactor)
        if let bounds = bounds {
            snapped = snapped.intersection(bounds.standardized)
        }
        return snapped
    }

    /// Nudges a selection rectangle by `pixels` physical pixels along `direction`, keeping size intact and clamped to `bounds`.
    public static func nudge(
        _ rect: Rect2D,
        direction: NudgeDirection,
        pixels: Int = 1,
        scaleFactor: Double = 1.0,
        bounds: Rect2D
    ) -> Rect2D {
        let dxPixels: Int
        let dyPixels: Int
        switch direction {
        case .left:
            dxPixels = -pixels
            dyPixels = 0
        case .right:
            dxPixels = pixels
            dyPixels = 0
        case .up:
            dxPixels = 0
            dyPixels = -pixels
        case .down:
            dxPixels = 0
            dyPixels = pixels
        }
        return nudge(rect, dxPixels: dxPixels, dyPixels: dyPixels, scaleFactor: scaleFactor, bounds: bounds)
    }

    /// Nudges a selection rectangle by `(dxPixels, dyPixels)` physical pixels, keeping size intact and clamped to `bounds`.
    public static func nudge(
        _ rect: Rect2D,
        dxPixels: Int,
        dyPixels: Int,
        scaleFactor: Double = 1.0,
        bounds: Rect2D
    ) -> Rect2D {
        let scale = scaleFactor > 0 ? scaleFactor : 1.0
        let b = bounds.standardized
        let r = rect.standardized

        let width = min(r.width, b.width)
        let height = min(r.height, b.height)

        let rawX = r.x + Double(dxPixels) / scale
        let rawY = r.y + Double(dyPixels) / scale

        let minX = b.minX
        let maxX = max(b.minX, b.maxX - width)
        let minY = b.minY
        let maxY = max(b.minY, b.maxY - height)

        let clampedX = min(maxX, max(minX, rawX))
        let clampedY = min(maxY, max(minY, rawY))

        let snappedX = (clampedX * scale).rounded() / scale
        let snappedY = (clampedY * scale).rounded() / scale
        let finalX = min(maxX, max(minX, snappedX))
        let finalY = min(maxY, max(minY, snappedY))

        return Rect2D(x: finalX, y: finalY, width: width, height: height)
    }

    /// Resizes a single edge of `rect` outward (positive) or inward (negative) by `outwardPixels` physical pixels,
    /// enforcing a minimum size and clamping cleanly within `bounds`.
    public static func resizeEdge(
        _ rect: Rect2D,
        edge: SelectionEdge,
        outwardPixels: Int,
        scaleFactor: Double = 1.0,
        minSizePixels: Int = 1,
        bounds: Rect2D
    ) -> Rect2D {
        let scale = scaleFactor > 0 ? scaleFactor : 1.0
        let b = bounds.standardized
        let r = rect.standardized
        let delta = Double(outwardPixels) / scale
        let minStep = Double(max(1, minSizePixels)) / scale

        var x1 = max(b.minX, min(b.maxX, r.minX))
        var y1 = max(b.minY, min(b.maxY, r.minY))
        var x2 = max(x1, min(b.maxX, r.maxX))
        var y2 = max(y1, min(b.maxY, r.maxY))

        switch edge {
        case .left:
            let proposed = ((x1 - delta) * scale).rounded() / scale
            x1 = max(b.minX, min(x2 - minStep, proposed))
        case .right:
            let proposed = ((x2 + delta) * scale).rounded() / scale
            x2 = min(b.maxX, max(x1 + minStep, proposed))
        case .top:
            let proposed = ((y1 - delta) * scale).rounded() / scale
            y1 = max(b.minY, min(y2 - minStep, proposed))
        case .bottom:
            let proposed = ((y2 + delta) * scale).rounded() / scale
            y2 = min(b.maxY, max(y1 + minStep, proposed))
        }

        return Rect2D(x: x1, y: y1, width: max(0, x2 - x1), height: max(0, y2 - y1))
    }

    /// Resizes `rect` by `(dwPixels, dhPixels)` physical pixels, either expanding from top-left or symmetrically
    /// around its center (`centerAnchored: true`), clamped to `minSizePixels` and `bounds`.
    public static func resizeByPixels(
        _ rect: Rect2D,
        dwPixels: Int,
        dhPixels: Int,
        centerAnchored: Bool = false,
        scaleFactor: Double = 1.0,
        minSizePixels: Int = 1,
        bounds: Rect2D
    ) -> Rect2D {
        let scale = scaleFactor > 0 ? scaleFactor : 1.0
        let b = bounds.standardized
        let r = rect.standardized
        let dw = Double(dwPixels) / scale
        let dh = Double(dhPixels) / scale
        let minSize = Double(max(1, minSizePixels)) / scale

        let raw: Rect2D
        if centerAnchored {
            let nextW = max(minSize, min(b.width, r.width + dw))
            let nextH = max(minSize, min(b.height, r.height + dh))
            let proposedX = r.midX - nextW * 0.5
            let proposedY = r.midY - nextH * 0.5
            let clampedX = max(b.minX, min(b.maxX - nextW, proposedX))
            let clampedY = max(b.minY, min(b.maxY - nextH, proposedY))
            raw = Rect2D(x: clampedX, y: clampedY, width: nextW, height: nextH)
        } else {
            let maxAvailW = max(0, b.maxX - r.minX)
            let maxAvailH = max(0, b.maxY - r.minY)
            let nextW = max(min(minSize, maxAvailW), min(maxAvailW, r.width + dw))
            let nextH = max(min(minSize, maxAvailH), min(maxAvailH, r.height + dh))
            raw = Rect2D(x: r.minX, y: r.minY, width: nextW, height: nextH)
        }

        return snapToPixelGrid(raw, scaleFactor: scale).intersection(b)
    }
}
