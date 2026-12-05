import Foundation

/// Stationary frame bands (sticky headers, sticky footers, right scrollbars) excluded from scroll displacement matching.
public struct StickyBands: Equatable, Hashable, Sendable {
    public let topHeight: Int
    public let bottomHeight: Int
    public let rightScrollbarWidth: Int

    public static let zero = StickyBands()

    public init(topHeight: Int = 0, bottomHeight: Int = 0, rightScrollbarWidth: Int = 0) {
        self.topHeight = max(0, topHeight)
        self.bottomHeight = max(0, bottomHeight)
        self.rightScrollbarWidth = max(0, rightScrollbarWidth)
    }

    /// Clamped active vertical row range `[stickyTop, height - stickyBottom)`.
    public func activeVerticalRange(forFrameHeight height: Int) -> Range<Int> {
        guard height > 0 else { return 0..<0 }
        let clampedTop = min(max(0, topHeight), height)
        let clampedBottom = max(clampedTop, min(height, height - max(0, bottomHeight)))
        return clampedTop..<clampedBottom
    }

    /// Clamped active horizontal column range `[0, width - rightScrollbarWidth)`.
    public func activeHorizontalRange(forFrameWidth width: Int) -> Range<Int> {
        guard width > 0 else { return 0..<0 }
        let activeW = max(0, width - max(0, rightScrollbarWidth))
        return 0..<activeW
    }
}

/// Detailed result from comparing two consecutive frames for stationary bands and frame identity.
public struct StickyBandAnalysis: Equatable, Sendable {
    public let bands: StickyBands
    public let isIdenticalFrame: Bool
    public let meanFrameDifference: Double

    public init(bands: StickyBands, isIdenticalFrame: Bool, meanFrameDifference: Double) {
        self.bands = bands
        self.isIdenticalFrame = isIdenticalFrame
        self.meanFrameDifference = meanFrameDifference
    }
}

/// Detects stationary sticky headers, sticky footers, and right-edge scrollbars by comparing
/// consecutive same-size frames row-by-row and column-by-column in Luma8 space.
public struct StickyBandDetector: Equatable, Sendable {
    /// Maximum per-row mean absolute luma difference (0...255) considered stationary.
    public let rowDiffThreshold: Double
    /// Maximum per-column mean absolute luma difference (0...255) considered stationary.
    public let colDiffThreshold: Double
    /// Maximum whole-frame mean absolute luma difference (0...255) considered an identical frame.
    public let identicalFrameDiffThreshold: Double
    /// Maximum fraction of frame height allowed for a sticky top band (prevents consuming the frame).
    public let maxTopFraction: Double
    /// Maximum fraction of frame height allowed for a sticky bottom band (prevents consuming the frame).
    public let maxBottomFraction: Double
    /// Absolute cap in pixels on detected right scrollbar width.
    public let maxScrollbarWidth: Int
    /// Maximum fraction of frame width allowed for a right scrollbar.
    public let maxScrollbarFraction: Double

    public init(
        rowDiffThreshold: Double = 1.5,
        colDiffThreshold: Double = 2.0,
        identicalFrameDiffThreshold: Double = 0.75,
        maxTopFraction: Double = 1.0 / 3.0,
        maxBottomFraction: Double = 1.0 / 3.0,
        maxScrollbarWidth: Int = 28,
        maxScrollbarFraction: Double = 1.0 / 8.0
    ) {
        self.rowDiffThreshold = max(0.0, rowDiffThreshold)
        self.colDiffThreshold = max(0.0, colDiffThreshold)
        self.identicalFrameDiffThreshold = max(0.0, identicalFrameDiffThreshold)
        self.maxTopFraction = min(0.45, max(0.0, maxTopFraction))
        self.maxBottomFraction = min(0.45, max(0.0, maxBottomFraction))
        self.maxScrollbarWidth = max(0, maxScrollbarWidth)
        self.maxScrollbarFraction = min(0.25, max(0.0, maxScrollbarFraction))
    }

    /// Detects contiguous stationary top rows, bottom rows, and right scrollbar columns.
    /// Returns `.zero` for empty, mismatched, or completely identical frames.
    public func detect(previous: PixelBuffer, current: PixelBuffer) -> StickyBands {
        analyze(previous: previous, current: current).bands
    }

    /// Compares two same-size frames and returns detected sticky bands alongside identical-frame status.
    public func analyze(previous: PixelBuffer, current: PixelBuffer) -> StickyBandAnalysis {
        guard !previous.isEmpty,
              !current.isEmpty,
              previous.width == current.width,
              previous.height == current.height else {
            return StickyBandAnalysis(bands: .zero, isIdenticalFrame: false, meanFrameDifference: 255.0)
        }

        let width = previous.width
        let height = previous.height
        let prevLuma = previous.toLuma8()
        let currLuma = current.toLuma8()
        let prevStride = prevLuma.bytesPerRow
        let currStride = currLuma.bytesPerRow

        return prevLuma.bytes.withUnsafeBufferPointer { prevBuf in
            currLuma.bytes.withUnsafeBufferPointer { currBuf in
                guard let prevBase = prevBuf.baseAddress,
                      let currBase = currBuf.baseAddress else {
                    return StickyBandAnalysis(bands: .zero, isIdenticalFrame: false, meanFrameDifference: 255.0)
                }

                // Pass 1 (fused): Whole-frame identity check + row-by-row stationarity excluding the
                // potential right-scrollbar margin so a moving thumb cannot break header/footer detection.
                let maxScrollbar = min(maxScrollbarWidth, Int(Double(width) * maxScrollbarFraction))
                let rowEvalWidth = (width >= 64 && maxScrollbar > 0) ? (width - maxScrollbar) : width
                let invRowEvalWidth = 1.0 / Double(max(1, rowEvalWidth))

                let pixelNoiseThreshold = 3
                let minChangedPixelsForRow = max(2, width / 50)
                var totalAbsDiff: Int64 = 0
                var totalChangedPixels = 0
                var changedRowCount = 0
                var rowDiffs = [Double](repeating: 0.0, count: height)

                for y in 0..<height {
                    let pRow = y * prevStride
                    let cRow = y * currStride
                    var evalSum = 0
                    var rowChanged = 0
                    var x = 0
                    while x < rowEvalWidth {
                        let diff = abs(Int(prevBase[pRow + x]) - Int(currBase[cRow + x]))
                        evalSum += diff
                        if diff > pixelNoiseThreshold {
                            rowChanged += 1
                        }
                        x += 1
                    }
                    var tailSum = 0
                    while x < width {
                        let diff = abs(Int(prevBase[pRow + x]) - Int(currBase[cRow + x]))
                        tailSum += diff
                        if diff > pixelNoiseThreshold {
                            rowChanged += 1
                        }
                        x += 1
                    }
                    rowDiffs[y] = Double(evalSum) * invRowEvalWidth
                    totalAbsDiff += Int64(evalSum + tailSum)
                    totalChangedPixels += rowChanged
                    if rowChanged >= minChangedPixelsForRow {
                        changedRowCount += 1
                    }
                }

                let totalPixels = Double(width * height)
                let meanFrameDiff = Double(totalAbsDiff) / totalPixels
                let changedPixelRatio = Double(totalChangedPixels) / totalPixels
                let changedRowRatio = Double(changedRowCount) / Double(height)

                let isLocalizedBlinkOnly = changedPixelRatio <= 0.008
                    && changedRowRatio <= 0.08
                    && meanFrameDiff <= 2.5

                if meanFrameDiff <= identicalFrameDiffThreshold || isLocalizedBlinkOnly {
                    return StickyBandAnalysis(
                        bands: .zero,
                        isIdenticalFrame: true,
                        meanFrameDifference: meanFrameDiff
                    )
                }

                let maxTop = Int(Double(height) * maxTopFraction)
                let maxBottom = Int(Double(height) * maxBottomFraction)

                var topHeight = 0
                while topHeight < maxTop && rowDiffs[topHeight] <= rowDiffThreshold {
                    topHeight += 1
                }

                var bottomHeight = 0
                while bottomHeight < maxBottom && rowDiffs[height - 1 - bottomHeight] <= rowDiffThreshold {
                    bottomHeight += 1
                }

                // Guarantee sufficient active vertical height remains for alignment.
                let minActiveHeight = min(height, max(16, height / 3))
                let maxCombined = max(0, height - minActiveHeight)
                if topHeight + bottomHeight > maxCombined {
                    let excess = (topHeight + bottomHeight) - maxCombined
                    let reduceTop = min(topHeight, excess / 2)
                    topHeight -= reduceTop
                    let rem1 = excess - reduceTop
                    let reduceBottom = min(bottomHeight, rem1)
                    bottomHeight -= reduceBottom
                    let rem2 = rem1 - reduceBottom
                    if rem2 > 0 {
                        topHeight = max(0, topHeight - rem2)
                    }
                }

                let activeTop = topHeight
                let activeBottom = height - bottomHeight
                let activeHeight = activeBottom - activeTop

                // Pass 3: Column-by-column stationary right scrollbar detection across the active vertical region.
                var rightScrollbarWidth = 0
                if activeHeight > 0 && maxScrollbar > 0 {
                    let invActiveHeight = 1.0 / Double(activeHeight)
                    var colOffset = 0
                    while colOffset < maxScrollbar {
                        let x = width - 1 - colOffset
                        var sum = 0
                        for y in activeTop..<activeBottom {
                            sum += abs(Int(prevBase[y * prevStride + x]) - Int(currBase[y * currStride + x]))
                        }
                        let colMeanDiff = Double(sum) * invActiveHeight
                        if colMeanDiff <= colDiffThreshold {
                            rightScrollbarWidth += 1
                            colOffset += 1
                        } else {
                            break
                        }
                    }
                }

                let bands = StickyBands(
                    topHeight: topHeight,
                    bottomHeight: bottomHeight,
                    rightScrollbarWidth: rightScrollbarWidth
                )
                return StickyBandAnalysis(
                    bands: bands,
                    isIdenticalFrame: false,
                    meanFrameDifference: meanFrameDiff
                )
            }
        }
    }
}
