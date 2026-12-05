import Foundation

/// Four-way pixel edge measurement from a probe coordinate inside a `PixelBuffer`.
public struct PixelRulerMeasurement: Codable, Equatable, Hashable, Sendable {
    public let originX: Int
    public let originY: Int
    public let leftDistancePx: Int
    public let rightDistancePx: Int
    public let upDistancePx: Int
    public let downDistancePx: Int
    public let scaleFactor: Double

    public init(
        originX: Int,
        originY: Int,
        leftDistancePx: Int,
        rightDistancePx: Int,
        upDistancePx: Int,
        downDistancePx: Int,
        scaleFactor: Double = 2.0
    ) {
        self.originX = originX
        self.originY = originY
        self.leftDistancePx = max(0, leftDistancePx)
        self.rightDistancePx = max(0, rightDistancePx)
        self.upDistancePx = max(0, upDistancePx)
        self.downDistancePx = max(0, downDistancePx)
        self.scaleFactor = scaleFactor > 0 ? scaleFactor : 1.0
    }

    /// Total horizontal span in physical pixels (inclusive of origin pixel).
    public var horizontalSpanPx: Int {
        leftDistancePx + rightDistancePx + 1
    }

    /// Total vertical span in physical pixels (inclusive of origin pixel).
    public var verticalSpanPx: Int {
        upDistancePx + downDistancePx + 1
    }

    /// Logical horizontal span in points (`horizontalSpanPx / scaleFactor`).
    public var horizontalSpanPt: Double {
        Double(horizontalSpanPx) / scaleFactor
    }

    /// Logical vertical span in points (`verticalSpanPx / scaleFactor`).
    public var verticalSpanPt: Double {
        Double(verticalSpanPx) / scaleFactor
    }

    /// Logical top-left-origin segment for the horizontal measurement bar.
    public var horizontalSegment: (Point2D, Point2D) {
        let startX = Double(originX - leftDistancePx) / scaleFactor
        let endX = Double(originX + rightDistancePx + 1) / scaleFactor
        let y = Double(originY) / scaleFactor
        return (Point2D(x: startX, y: y), Point2D(x: endX, y: y))
    }

    /// Logical top-left-origin segment for the vertical measurement bar.
    public var verticalSegment: (Point2D, Point2D) {
        let x = Double(originX) / scaleFactor
        let startY = Double(originY - upDistancePx) / scaleFactor
        let endY = Double(originY + downDistancePx + 1) / scaleFactor
        return (Point2D(x: x, y: startY), Point2D(x: x, y: endY))
    }

    /// Human-readable label for the horizontal span.
    public var horizontalLabel: String {
        Self.formatSpan(px: horizontalSpanPx, pt: horizontalSpanPt, scaleFactor: scaleFactor)
    }

    /// Human-readable label for the vertical span.
    public var verticalLabel: String {
        Self.formatSpan(px: verticalSpanPx, pt: verticalSpanPt, scaleFactor: scaleFactor)
    }

    /// Creates a vector `.ruler` `AnnotationElement` for the horizontal span.
    public func makeHorizontalRulerAnnotation(
        color: RGBA8Color = .crimson,
        strokeWidth: Double = 1.5,
        fontSize: Double = 12.0
    ) -> AnnotationElement {
        let seg = horizontalSegment
        return AnnotationElement(
            kind: .ruler,
            startPoint: seg.0,
            endPoint: seg.1,
            color: color,
            strokeWidth: strokeWidth,
            fontSize: fontSize,
            text: horizontalLabel,
            isHorizontal: true
        )
    }

    /// Creates a vector `.ruler` `AnnotationElement` for the vertical span.
    public func makeVerticalRulerAnnotation(
        color: RGBA8Color = .crimson,
        strokeWidth: Double = 1.5,
        fontSize: Double = 12.0
    ) -> AnnotationElement {
        let seg = verticalSegment
        return AnnotationElement(
            kind: .ruler,
            startPoint: seg.0,
            endPoint: seg.1,
            color: color,
            strokeWidth: strokeWidth,
            fontSize: fontSize,
            text: verticalLabel,
            isHorizontal: false
        )
    }

    private static func formatSpan(px: Int, pt: Double, scaleFactor: Double) -> String {
        if abs(scaleFactor - 1.0) < 0.01 {
            return "\(px)px"
        }
        let roundedPt = (pt * 10.0).rounded() / 10.0
        if abs(roundedPt - roundedPt.rounded()) < 0.001 {
            return "\(Int(roundedPt.rounded()))pt (\(px)px)"
        }
        let locale = Locale(identifier: "en_US_POSIX")
        return "\(String(format: "%.1f", locale: locale, roundedPt))pt (\(px)px)"
    }
}

/// Pure-Foundation four-way edge detector for Screen Pixel Ruler measurements.
public enum PixelRulerEngine {
    /// Scans left, right, up, and down from `(x, y)` inside `buffer` until either the color Euclidean distance
    /// from the seed pixel or the adjacent-pixel local gradient exceeds `colorThreshold`, or a buffer edge is reached.
    public static func measure(
        in buffer: PixelBuffer,
        atX x: Int,
        y: Int,
        scaleFactor: Double = 2.0,
        colorThreshold: Double = 18.0
    ) -> PixelRulerMeasurement? {
        guard !buffer.isEmpty,
              x >= 0, x < buffer.width,
              y >= 0, y < buffer.height else {
            return nil
        }

        let threshold = max(0.0, colorThreshold)
        let thresholdSq = threshold * threshold
        let seed = buffer.rgba(atX: x, y: y)

        let left = scan(in: buffer, fromX: x, y: y, dx: -1, dy: 0, seed: seed, thresholdSq: thresholdSq)
        let right = scan(in: buffer, fromX: x, y: y, dx: 1, dy: 0, seed: seed, thresholdSq: thresholdSq)
        let up = scan(in: buffer, fromX: x, y: y, dx: 0, dy: -1, seed: seed, thresholdSq: thresholdSq)
        let down = scan(in: buffer, fromX: x, y: y, dx: 0, dy: 1, seed: seed, thresholdSq: thresholdSq)

        return PixelRulerMeasurement(
            originX: x,
            originY: y,
            leftDistancePx: left,
            rightDistancePx: right,
            upDistancePx: up,
            downDistancePx: down,
            scaleFactor: scaleFactor
        )
    }

    private static func scan(
        in buffer: PixelBuffer,
        fromX startX: Int,
        y startY: Int,
        dx: Int,
        dy: Int,
        seed: RGBA8Color,
        thresholdSq: Double
    ) -> Int {
        var prev = seed
        var cx = startX + dx
        var cy = startY + dy
        var distance = 0

        while cx >= 0 && cx < buffer.width && cy >= 0 && cy < buffer.height {
            let current = buffer.rgba(atX: cx, y: cy)
            let seedDistSq = colorDistanceSquared(current, seed)
            let localDistSq = colorDistanceSquared(current, prev)
            if seedDistSq > thresholdSq || localDistSq > thresholdSq {
                break
            }
            distance += 1
            prev = current
            cx += dx
            cy += dy
        }
        return distance
    }

    @inline(__always)
    private static func colorDistanceSquared(_ a: RGBA8Color, _ b: RGBA8Color) -> Double {
        let dr = Double(Int(a.r) - Int(b.r))
        let dg = Double(Int(a.g) - Int(b.g))
        let db = Double(Int(a.b) - Int(b.b))
        let da = Double(Int(a.a) - Int(b.a))
        return dr * dr + dg * dg + db * db + da * da
    }
}
