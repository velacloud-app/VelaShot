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
        analyze(previous: previous, current: current, priorBands: nil)
    }

    /// Compares two same-size frames and returns detected sticky bands alongside identical-frame status.
    ///
    /// When `priorBands` is supplied (monotonic shrinking mode for subsequent scrolling frames), performs
    /// a fast SIMD16 sampled identical-frame check and only scans rows/columns within `priorBands`,
    /// terminating immediately at the first non-stationary row or column.
    public func analyze(
        previous: PixelBuffer,
        current: PixelBuffer,
        priorBands: StickyBands?
    ) -> StickyBandAnalysis {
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
        let requiredPrevBytes = (height - 1) * prevStride + width
        let requiredCurrBytes = (height - 1) * currStride + width

        return prevLuma.bytes.withUnsafeBufferPointer { prevBuf in
            currLuma.bytes.withUnsafeBufferPointer { currBuf in
                guard let prevBase = prevBuf.baseAddress,
                      let currBase = currBuf.baseAddress,
                      prevBuf.count >= requiredPrevBytes,
                      currBuf.count >= requiredCurrBytes else {
                    return StickyBandAnalysis(bands: .zero, isIdenticalFrame: false, meanFrameDifference: 255.0)
                }

                let maxScrollbarCap = min(maxScrollbarWidth, Int(Double(width) * maxScrollbarFraction))
                let rowEvalWidth = (width >= 64 && maxScrollbarCap > 0) ? (width - maxScrollbarCap) : width
                let invRowEvalWidth = 1.0 / Double(max(1, rowEvalWidth))
                let pixelNoiseThreshold: UInt8 = 3
                let minChangedPixelsForRow = max(2, width / 50)
                let maxTopCap = Int(Double(height) * maxTopFraction)
                let maxBottomCap = Int(Double(height) * maxBottomFraction)

                if let prior = priorBands {
                    // Fast path (monotonic shrinking): SIMD16 sampled identical-frame check across full width.
                    let sampleStepY = max(1, height / 180)
                    var totalAbsDiff: Int64 = 0
                    var totalChangedPixels = 0
                    var changedRowCount = 0
                    var sampledRowCount = 0

                    var y = 0
                    while y < height {
                        let pRow = prevBase.advanced(by: y * prevStride)
                        let cRow = currBase.advanced(by: y * currStride)
                        let seg = rowSegmentDiffSIMD16(
                            prevRow: pRow,
                            currRow: cRow,
                            startX: 0,
                            endX: width,
                            noiseThreshold: pixelNoiseThreshold
                        )
                        totalAbsDiff += Int64(seg.absDiffSum)
                        totalChangedPixels += seg.changedCount
                        if seg.changedCount >= minChangedPixelsForRow {
                            changedRowCount += 1
                        }
                        sampledRowCount += 1
                        y += sampleStepY
                    }

                    let totalSampledPixels = Double(max(1, width * sampledRowCount))
                    let meanFrameDiff = Double(totalAbsDiff) / totalSampledPixels
                    let changedPixelRatio = Double(totalChangedPixels) / totalSampledPixels
                    let changedRowRatio = Double(changedRowCount) / Double(max(1, sampledRowCount))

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

                    // Only verify rows inside `prior`, stopping at the very first non-stationary row.
                    let maxTop = min(maxTopCap, prior.topHeight)
                    var topHeight = 0
                    while topHeight < maxTop {
                        let pRow = prevBase.advanced(by: topHeight * prevStride)
                        let cRow = currBase.advanced(by: topHeight * currStride)
                        let evalSum = rowAbsDiffSumSIMD16(
                            prevRow: pRow,
                            currRow: cRow,
                            startX: 0,
                            endX: rowEvalWidth
                        )
                        if Double(evalSum) * invRowEvalWidth <= rowDiffThreshold {
                            topHeight += 1
                        } else {
                            break
                        }
                    }

                    let maxBottom = min(maxBottomCap, prior.bottomHeight)
                    var bottomHeight = 0
                    while bottomHeight < maxBottom {
                        let rowY = height - 1 - bottomHeight
                        let pRow = prevBase.advanced(by: rowY * prevStride)
                        let cRow = currBase.advanced(by: rowY * currStride)
                        let evalSum = rowAbsDiffSumSIMD16(
                            prevRow: pRow,
                            currRow: cRow,
                            startX: 0,
                            endX: rowEvalWidth
                        )
                        if Double(evalSum) * invRowEvalWidth <= rowDiffThreshold {
                            bottomHeight += 1
                        } else {
                            break
                        }
                    }

                    clampStickyVerticalBands(
                        topHeight: &topHeight,
                        bottomHeight: &bottomHeight,
                        frameHeight: height
                    )

                    let scrollbarLimit = min(maxScrollbarCap, prior.rightScrollbarWidth)
                    let rightScrollbarWidth = detectRightScrollbarWidth(
                        prevBase: prevBase,
                        prevStride: prevStride,
                        currBase: currBase,
                        currStride: currStride,
                        width: width,
                        activeTop: topHeight,
                        activeBottom: height - bottomHeight,
                        maxScrollbar: scrollbarLimit
                    )

                    return StickyBandAnalysis(
                        bands: StickyBands(
                            topHeight: topHeight,
                            bottomHeight: bottomHeight,
                            rightScrollbarWidth: rightScrollbarWidth
                        ),
                        isIdenticalFrame: false,
                        meanFrameDifference: meanFrameDiff
                    )
                }

                // Full pass (priorBands == nil): Fused SIMD16 whole-frame identity check + per-row stationarity
                // excluding the potential right-scrollbar margin so a moving thumb cannot break header/footer detection.
                var totalAbsDiff: Int64 = 0
                var totalChangedPixels = 0
                var changedRowCount = 0
                var rowDiffs = [Double](repeating: 0.0, count: height)

                for y in 0..<height {
                    let pRow = prevBase.advanced(by: y * prevStride)
                    let cRow = currBase.advanced(by: y * currStride)

                    let evalSeg = rowSegmentDiffSIMD16(
                        prevRow: pRow,
                        currRow: cRow,
                        startX: 0,
                        endX: rowEvalWidth,
                        noiseThreshold: pixelNoiseThreshold
                    )
                    let tailSeg: (absDiffSum: Int, changedCount: Int)
                    if rowEvalWidth < width {
                        tailSeg = rowSegmentDiffSIMD16(
                            prevRow: pRow,
                            currRow: cRow,
                            startX: rowEvalWidth,
                            endX: width,
                            noiseThreshold: pixelNoiseThreshold
                        )
                    } else {
                        tailSeg = (0, 0)
                    }

                    rowDiffs[y] = Double(evalSeg.absDiffSum) * invRowEvalWidth
                    totalAbsDiff += Int64(evalSeg.absDiffSum + tailSeg.absDiffSum)
                    let rowChanged = evalSeg.changedCount + tailSeg.changedCount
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

                var topHeight = 0
                while topHeight < maxTopCap && rowDiffs[topHeight] <= rowDiffThreshold {
                    topHeight += 1
                }

                var bottomHeight = 0
                while bottomHeight < maxBottomCap && rowDiffs[height - 1 - bottomHeight] <= rowDiffThreshold {
                    bottomHeight += 1
                }

                clampStickyVerticalBands(
                    topHeight: &topHeight,
                    bottomHeight: &bottomHeight,
                    frameHeight: height
                )

                let rightScrollbarWidth = detectRightScrollbarWidth(
                    prevBase: prevBase,
                    prevStride: prevStride,
                    currBase: currBase,
                    currStride: currStride,
                    width: width,
                    activeTop: topHeight,
                    activeBottom: height - bottomHeight,
                    maxScrollbar: maxScrollbarCap
                )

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

    // MARK: - Private SIMD16 & Band Helpers

    @inline(__always)
    private func rowSegmentDiffSIMD16(
        prevRow: UnsafePointer<UInt8>,
        currRow: UnsafePointer<UInt8>,
        startX: Int,
        endX: Int,
        noiseThreshold: UInt8
    ) -> (absDiffSum: Int, changedCount: Int) {
        let prevRaw = UnsafeRawPointer(prevRow)
        let currRaw = UnsafeRawPointer(currRow)
        let thresholdVec = SIMD16<UInt8>(repeating: noiseThreshold)
        let onesVec = SIMD16<UInt8>(repeating: 1)
        let zeroVec = SIMD16<UInt8>.zero

        var totalSum = 0
        var totalChanged = 0
        var x = startX

        while x + 16 <= endX {
            var chunkSum16 = SIMD16<UInt16>.zero
            var chunkChanged8 = SIMD16<UInt8>.zero
            var iters = 0
            // 200 iterations keeps per-lane UInt16 sum <= 51,000 (< 65,535) and UInt8 count <= 200 (< 255).
            while x + 16 <= endX && iters < 200 {
                let pv = prevRaw.loadUnaligned(fromByteOffset: x, as: SIMD16<UInt8>.self)
                let cv = currRaw.loadUnaligned(fromByteOffset: x, as: SIMD16<UInt8>.self)
                let diff = pointwiseMax(pv, cv) &- pointwiseMin(pv, cv)
                chunkSum16 &+= SIMD16<UInt16>(truncatingIfNeeded: diff)
                let mask = diff .> thresholdVec
                chunkChanged8 &+= zeroVec.replacing(with: onesVec, where: mask)
                x += 16
                iters += 1
            }
            totalSum += Int(SIMD16<UInt32>(truncatingIfNeeded: chunkSum16).wrappedSum())
            totalChanged += Int(SIMD16<UInt32>(truncatingIfNeeded: chunkChanged8).wrappedSum())
        }

        let threshInt = Int(noiseThreshold)
        while x < endX {
            let diff = abs(Int(prevRow[x]) - Int(currRow[x]))
            totalSum += diff
            if diff > threshInt {
                totalChanged += 1
            }
            x += 1
        }
        return (totalSum, totalChanged)
    }

    @inline(__always)
    private func rowAbsDiffSumSIMD16(
        prevRow: UnsafePointer<UInt8>,
        currRow: UnsafePointer<UInt8>,
        startX: Int,
        endX: Int
    ) -> Int {
        let prevRaw = UnsafeRawPointer(prevRow)
        let currRaw = UnsafeRawPointer(currRow)
        var totalSum = 0
        var x = startX

        while x + 16 <= endX {
            var chunkSum16 = SIMD16<UInt16>.zero
            var iters = 0
            while x + 16 <= endX && iters < 200 {
                let pv = prevRaw.loadUnaligned(fromByteOffset: x, as: SIMD16<UInt8>.self)
                let cv = currRaw.loadUnaligned(fromByteOffset: x, as: SIMD16<UInt8>.self)
                let diff = pointwiseMax(pv, cv) &- pointwiseMin(pv, cv)
                chunkSum16 &+= SIMD16<UInt16>(truncatingIfNeeded: diff)
                x += 16
                iters += 1
            }
            totalSum += Int(SIMD16<UInt32>(truncatingIfNeeded: chunkSum16).wrappedSum())
        }

        while x < endX {
            totalSum += abs(Int(prevRow[x]) - Int(currRow[x]))
            x += 1
        }
        return totalSum
    }

    private func clampStickyVerticalBands(
        topHeight: inout Int,
        bottomHeight: inout Int,
        frameHeight: Int
    ) {
        // Guarantee sufficient active vertical height remains for alignment.
        let minActiveHeight = min(frameHeight, max(16, frameHeight / 3))
        let maxCombined = max(0, frameHeight - minActiveHeight)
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
    }

    private func detectRightScrollbarWidth(
        prevBase: UnsafePointer<UInt8>,
        prevStride: Int,
        currBase: UnsafePointer<UInt8>,
        currStride: Int,
        width: Int,
        activeTop: Int,
        activeBottom: Int,
        maxScrollbar: Int
    ) -> Int {
        let activeHeight = activeBottom - activeTop
        guard activeHeight > 0 && maxScrollbar > 0 else { return 0 }
        let invActiveHeight = 1.0 / Double(activeHeight)
        var rightScrollbarWidth = 0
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
        return rightScrollbarWidth
    }
}
