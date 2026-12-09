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

    /// Zero-allocation four-way edge scan operating directly on a 4-channel 8-bit pixel buffer pointer
    /// (`RGBA`, `BGRA`, `ARGB`, or `ABGR` — 4-channel Euclidean distance squared is permutation-invariant).
    /// Produces bit-exact results identical to `measure(in:atX:y:scaleFactor:colorThreshold:)`.
    public static func measureDirect4Channel(
        baseAddress: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        atX x: Int,
        y: Int,
        scaleFactor: Double = 2.0,
        colorThreshold: Double = 18.0
    ) -> PixelRulerMeasurement? {
        guard width > 0,
              height > 0,
              bytesPerRow >= width * 4,
              x >= 0, x < width,
              y >= 0, y < height else {
            return nil
        }

        let threshold = max(0.0, colorThreshold)
        let thresholdSq = threshold * threshold
        // Maximum possible 4-channel squared Euclidean distance is 4 * 255^2 = 260,100 (fits cleanly in Int32).
        // For any non-negative integer d <= 260,100, Double(d) > thresholdSq iff d > Int32(floor(thresholdSq)).
        let thresholdSqInt: Int32
        if !thresholdSq.isFinite || thresholdSq >= 260_100.0 {
            thresholdSqInt = Int32.max
        } else {
            thresholdSqInt = Int32(floor(thresholdSq))
        }

        let seedPtr = baseAddress.advanced(by: y * bytesPerRow + x * 4)
        let s0 = Int32(seedPtr[0])
        let s1 = Int32(seedPtr[1])
        let s2 = Int32(seedPtr[2])
        let s3 = Int32(seedPtr[3])

        let left = scanDirect4Channel(
            seedPtr: seedPtr,
            byteStep: -4,
            maxSteps: x,
            s0: s0, s1: s1, s2: s2, s3: s3,
            thresholdSqInt: thresholdSqInt
        )
        let right = scanDirect4Channel(
            seedPtr: seedPtr,
            byteStep: 4,
            maxSteps: width - 1 - x,
            s0: s0, s1: s1, s2: s2, s3: s3,
            thresholdSqInt: thresholdSqInt
        )
        let up = scanDirect4Channel(
            seedPtr: seedPtr,
            byteStep: -bytesPerRow,
            maxSteps: y,
            s0: s0, s1: s1, s2: s2, s3: s3,
            thresholdSqInt: thresholdSqInt
        )
        let down = scanDirect4Channel(
            seedPtr: seedPtr,
            byteStep: bytesPerRow,
            maxSteps: height - 1 - y,
            s0: s0, s1: s1, s2: s2, s3: s3,
            thresholdSqInt: thresholdSqInt
        )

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

    @inline(__always)
    private static func scanDirect4Channel(
        seedPtr: UnsafePointer<UInt8>,
        byteStep: Int,
        maxSteps: Int,
        s0: Int32,
        s1: Int32,
        s2: Int32,
        s3: Int32,
        thresholdSqInt: Int32
    ) -> Int {
        guard maxSteps > 0 else { return 0 }
        var p0 = s0
        var p1 = s1
        var p2 = s2
        var p3 = s3
        var ptr = seedPtr
        var distance = 0

        while distance < maxSteps {
            ptr = ptr.advanced(by: byteStep)
            let c0 = Int32(ptr[0])
            let c1 = Int32(ptr[1])
            let c2 = Int32(ptr[2])
            let c3 = Int32(ptr[3])

            let sd0 = c0 - s0
            let sd1 = c1 - s1
            let sd2 = c2 - s2
            let sd3 = c3 - s3
            if sd0 * sd0 + sd1 * sd1 + sd2 * sd2 + sd3 * sd3 > thresholdSqInt {
                break
            }

            let ld0 = c0 - p0
            let ld1 = c1 - p1
            let ld2 = c2 - p2
            let ld3 = c3 - p3
            if ld0 * ld0 + ld1 * ld1 + ld2 * ld2 + ld3 * ld3 > thresholdSqInt {
                break
            }

            distance += 1
            p0 = c0
            p1 = c1
            p2 = c2
            p3 = c3
        }
        return distance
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
