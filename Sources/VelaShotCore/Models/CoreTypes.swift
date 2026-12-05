import Foundation

/// 8-bit sRGB color value.
public struct RGBA8Color: Codable, Equatable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init(hex: UInt32, alpha: UInt8 = 255) {
        self.r = UInt8((hex >> 16) & 0xFF)
        self.g = UInt8((hex >> 8) & 0xFF)
        self.b = UInt8(hex & 0xFF)
        self.a = alpha
    }

    public static let velaNavy = RGBA8Color(hex: 0x123747)
    public static let velaTeal = RGBA8Color(hex: 0x26B8AB)
    public static let liquidBlue = RGBA8Color(hex: 0x0A84FF)
    public static let skyCyan = RGBA8Color(hex: 0x38BDF8)
    public static let crimson = RGBA8Color(hex: 0xE5484D)
    public static let amber = RGBA8Color(hex: 0xF5A524)
    public static let white = RGBA8Color(hex: 0xFFFFFF)
    public static let black = RGBA8Color(hex: 0x000000)
}

/// Pure-Foundation 2D point.
public struct Point2D: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = Point2D(x: 0, y: 0)

    public func offset(dx: Double, dy: Double) -> Point2D {
        Point2D(x: x + dx, y: y + dy)
    }

    public func distance(to other: Point2D) -> Double {
        hypot(x - other.x, y - other.y)
    }
}

/// Pure-Foundation 2D size.
public struct Size2D: Codable, Equatable, Hashable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public static let zero = Size2D(width: 0, height: 0)
}

/// Pure-Foundation 2D rectangle (origin + size).
public struct Rect2D: Codable, Equatable, Hashable, Sendable {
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

    public static let zero = Rect2D(x: 0, y: 0, width: 0, height: 0)

    public var minX: Double { min(x, x + width) }
    public var maxX: Double { max(x, x + width) }
    public var minY: Double { min(y, y + height) }
    public var maxY: Double { max(y, y + height) }
    public var midX: Double { (minX + maxX) * 0.5 }
    public var midY: Double { (minY + maxY) * 0.5 }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public var standardized: Rect2D {
        Rect2D(x: minX, y: minY, width: abs(width), height: abs(height))
    }

    public func contains(_ point: Point2D) -> Bool {
        let r = standardized
        return point.x >= r.x && point.x <= r.x + r.width && point.y >= r.y && point.y <= r.y + r.height
    }

    public func insetBy(dx: Double, dy: Double) -> Rect2D {
        let r = standardized
        return Rect2D(x: r.x + dx, y: r.y + dy, width: max(0, r.width - 2 * dx), height: max(0, r.height - 2 * dy))
    }

    public func offsetBy(dx: Double, dy: Double) -> Rect2D {
        Rect2D(x: x + dx, y: y + dy, width: width, height: height)
    }

    public func intersection(_ other: Rect2D) -> Rect2D {
        let a = standardized
        let b = other.standardized
        let ix1 = max(a.x, b.x)
        let iy1 = max(a.y, b.y)
        let ix2 = min(a.x + a.width, b.x + b.width)
        let iy2 = min(a.y + a.height, b.y + b.height)
        guard ix2 > ix1, iy2 > iy1 else { return .zero }
        return Rect2D(x: ix1, y: iy1, width: ix2 - ix1, height: iy2 - iy1)
    }

    public func union(_ other: Rect2D) -> Rect2D {
        if isEmpty { return other.standardized }
        if other.isEmpty { return standardized }
        let a = standardized
        let b = other.standardized
        let ux1 = min(a.x, b.x)
        let uy1 = min(a.y, b.y)
        let ux2 = max(a.x + a.width, b.x + b.width)
        let uy2 = max(a.y + a.height, b.y + b.height)
        return Rect2D(x: ux1, y: uy1, width: ux2 - ux1, height: uy2 - uy1)
    }
}

/// Supported color picker copy formats.
public enum ColorFormat: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case hex
    case rgb
    case hsl
    case swiftUI

    public var next: ColorFormat {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .hex }
        return all[(idx + 1) % all.count]
    }
}

/// Backdrop visual beautification preset & parameters.
public struct BackdropStyle: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var presetId: String
    public var startColor: RGBA8Color
    public var endColor: RGBA8Color
    public var angleDegrees: Double
    public var padding: Double
    public var cornerRadius: Double
    public var shadowRadius: Double
    public var shadowOpacity: Double

    public init(
        enabled: Bool = false,
        presetId: String = "vela-ocean",
        startColor: RGBA8Color = RGBA8Color(hex: 0x38BDF8),
        endColor: RGBA8Color = RGBA8Color(hex: 0x0A84FF),
        angleDegrees: Double = 135,
        padding: Double = 48,
        cornerRadius: Double = 14,
        shadowRadius: Double = 24,
        shadowOpacity: Double = 0.35
    ) {
        self.enabled = enabled
        self.presetId = presetId
        self.startColor = startColor
        self.endColor = endColor
        self.angleDegrees = angleDegrees
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.shadowRadius = shadowRadius
        self.shadowOpacity = shadowOpacity
    }

    public static let presets: [BackdropStyle] = [
        BackdropStyle(enabled: true, presetId: "vela-ocean", startColor: RGBA8Color(hex: 0x38BDF8), endColor: RGBA8Color(hex: 0x0A84FF), angleDegrees: 135),
        BackdropStyle(enabled: true, presetId: "sea-mist", startColor: RGBA8Color(hex: 0xEEF2FF), endColor: RGBA8Color(hex: 0xDCEAFE), angleDegrees: 145),
        BackdropStyle(enabled: true, presetId: "midnight-slate", startColor: RGBA8Color(hex: 0x0F172A), endColor: RGBA8Color(hex: 0x1E293B), angleDegrees: 120),
        BackdropStyle(enabled: true, presetId: "sunset-coral", startColor: RGBA8Color(hex: 0xFF6B8B), endColor: RGBA8Color(hex: 0xFF9F43), angleDegrees: 135),
        BackdropStyle(enabled: true, presetId: "aurora-violet", startColor: RGBA8Color(hex: 0x4F46E5), endColor: RGBA8Color(hex: 0x38BDF8), angleDegrees: 135)
    ]
}

/// Available annotation tool types in Overlay & Standalone Editor.
public enum AnnotationToolKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case select
    case rectangle
    case ellipse
    case line
    case arrow
    case freehand
    case highlighter
    case text
    case stepCounter
    case mosaic
    case gaussianBlur
    case spotlight
    case smartErase
    case curtain
    case ruler
}

/// Non-destructive vector annotation item normalized in logical capture coordinates (top-left origin).
public struct AnnotationElement: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var kind: AnnotationToolKind
    public var rect: Rect2D
    public var startPoint: Point2D
    public var endPoint: Point2D
    public var points: [Point2D]
    public var color: RGBA8Color
    public var strokeWidth: Double
    public var fontSize: Double
    public var text: String
    public var stepNumber: Int
    public var filled: Bool
    /// Intensity for mosaic block size, blur radius, or spotlight dim opacity (0.1...0.95).
    public var intensity: Double
    /// Orientation flag for curtain (true = horizontal band) or ruler label.
    public var isHorizontal: Bool

    public init(
        id: UUID = UUID(),
        kind: AnnotationToolKind,
        rect: Rect2D = .zero,
        startPoint: Point2D = .zero,
        endPoint: Point2D = .zero,
        points: [Point2D] = [],
        color: RGBA8Color = .crimson,
        strokeWidth: Double = 3.0,
        fontSize: Double = 16.0,
        text: String = "",
        stepNumber: Int = 1,
        filled: Bool = false,
        intensity: Double = 0.65,
        isHorizontal: Bool = true
    ) {
        self.id = id
        self.kind = kind
        self.rect = rect
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.points = points
        self.color = color
        self.strokeWidth = strokeWidth
        self.fontSize = fontSize
        self.text = text
        self.stepNumber = stepNumber
        self.filled = filled
        self.intensity = intensity
        self.isHorizontal = isHorizontal
    }

    /// Bounding box used for hit testing and selection handles.
    public var boundingBox: Rect2D {
        switch kind {
        case .line, .arrow, .ruler:
            let x1 = min(startPoint.x, endPoint.x)
            let y1 = min(startPoint.y, endPoint.y)
            let x2 = max(startPoint.x, endPoint.x)
            let y2 = max(startPoint.y, endPoint.y)
            return Rect2D(x: x1, y: y1, width: max(4, x2 - x1), height: max(4, y2 - y1))
        case .freehand, .highlighter:
            guard let first = points.first else { return rect.standardized }
            var minX = first.x
            var maxX = first.x
            var minY = first.y
            var maxY = first.y
            for p in points {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            return Rect2D(x: minX, y: minY, width: max(4, maxX - minX), height: max(4, maxY - minY))
        case .stepCounter:
            let diameter = max(24, fontSize * 1.75)
            return Rect2D(x: startPoint.x - diameter * 0.5, y: startPoint.y - diameter * 0.5, width: diameter, height: diameter)
        default:
            return rect.standardized
        }
    }
}

/// Type of content pinned in a floating Pin window.
public enum PinContentKind: String, Codable, Equatable, Hashable, Sendable {
    case image
    case plainText
    case colorSwatch
}

/// Visual transform applied to a pinned floating window.
public struct PinTransform: Codable, Equatable, Hashable, Sendable {
    public var scale: Double
    public var rotationDegrees: Int
    public var flipHorizontal: Bool
    public var flipVertical: Bool
    public var opacity: Double

    public init(
        scale: Double = 1.0,
        rotationDegrees: Int = 0,
        flipHorizontal: Bool = false,
        flipVertical: Bool = false,
        opacity: Double = 1.0
    ) {
        self.scale = min(8.0, max(0.1, scale))
        let norm = ((rotationDegrees % 360) + 360) % 360
        self.rotationDegrees = norm
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
        self.opacity = min(1.0, max(0.15, opacity))
    }

    public mutating func zoom(factor: Double) {
        scale = min(8.0, max(0.1, scale * factor))
    }

    public mutating func rotate(byQuarterTurns turns: Int) {
        let next = rotationDegrees + turns * 90
        rotationDegrees = ((next % 360) + 360) % 360
    }

    public mutating func adjustOpacity(delta: Double) {
        opacity = min(1.0, max(0.15, opacity + delta))
    }
}

/// Complete state metadata for a pinned window, enabling Refresh Pin with preserved annotations.
public struct PinItemMetadata: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var groupId: UUID
    public var contentKind: PinContentKind
    public var sourceDisplayID: UInt32?
    public var sourceGlobalRect: Rect2D?
    public var captureScale: Double
    public var logicalSize: Size2D
    public var transform: PinTransform
    public var annotations: [AnnotationElement]
    public var isMouseThrough: Bool
    public var isPinnedToAllSpaces: Bool
    public var isFolded: Bool
    public var isHidden: Bool
    public var textContent: String?
    public var colorHex: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        groupId: UUID,
        contentKind: PinContentKind = .image,
        sourceDisplayID: UInt32? = nil,
        sourceGlobalRect: Rect2D? = nil,
        captureScale: Double = 2.0,
        logicalSize: Size2D,
        transform: PinTransform = PinTransform(),
        annotations: [AnnotationElement] = [],
        isMouseThrough: Bool = false,
        isPinnedToAllSpaces: Bool = true,
        isFolded: Bool = false,
        isHidden: Bool = false,
        textContent: String? = nil,
        colorHex: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.groupId = groupId
        self.contentKind = contentKind
        self.sourceDisplayID = sourceDisplayID
        self.sourceGlobalRect = sourceGlobalRect
        self.captureScale = max(1.0, captureScale)
        self.logicalSize = logicalSize
        self.transform = transform
        self.annotations = annotations
        self.isMouseThrough = isMouseThrough
        self.isPinnedToAllSpaces = isPinnedToAllSpaces
        self.isFolded = isFolded
        self.isHidden = isHidden
        self.textContent = textContent
        self.colorHex = colorHex
        self.createdAt = createdAt
    }

    public var canRefreshFromScreen: Bool {
        contentKind == .image && sourceGlobalRect != nil && !(sourceGlobalRect?.isEmpty ?? true)
    }
}
