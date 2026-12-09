import Foundation

/// Estimated vertical scroll displacement and match quality between two consecutive frames.
public struct StripAlignmentResult: Equatable, Sendable {
    public let deltaY: Int
    public let confidence: Double
    public let isIdenticalFrame: Bool
    public let matchedActiveBand: Range<Int>

    public init(
        deltaY: Int,
        confidence: Double,
        isIdenticalFrame: Bool,
        matchedActiveBand: Range<Int>
    ) {
        self.deltaY = max(0, deltaY)
        self.confidence = min(1.0, max(0.0, confidence))
        self.isIdenticalFrame = isIdenticalFrame
        self.matchedActiveBand = matchedActiveBand
    }
}

/// Two-stage coarse-to-fine vertical scroll displacement estimator operating in pure Luma8 space.
///
/// Stage 1 uses trimmed multi-bucket 1D row profiles (mean luminance + horizontal gradient energy)
/// to locate top-K candidate shifts robustly even in the presence of a blinking cursor or corner badge.
/// Stage 2 screens candidates with fast 2D truncated-L1 + zero-mean NCC, refines the winning peak at
/// exact 1-row vertical resolution (`stepY = 1`) to eliminate 1px edge bias on blocky chat/IDE UIs,
/// then computes outlier-trimmed confidence and guards against featureless or periodic ambiguity.
public struct StripAligner: Equatable, Sendable {
    /// Precomputed multi-bucket 1D row profiles and 4x vertical pyramid for a single Luma8 frame,
    /// cached across consecutive `align(...)` calls to eliminate redundant profile construction.
    public struct FrameProfileCache: Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let activeTop: Int
        public let activeHeight: Int
        public let activeWidth: Int
        public let bucketProfile: [Float]
        public let rowEnergy: [Float]
        public let pyramid4: [Float]
        public let pyramid4Energy: [Float]

        let bucketCount: Int
        let rowProfileStride: Int
        let rowStep: Int
        let pyramid4Height: Int

        func matches(
            width: Int,
            height: Int,
            activeTop: Int,
            activeHeight: Int,
            activeWidth: Int
        ) -> Bool {
            self.width == width
                && self.height == height
                && self.activeTop == activeTop
                && self.activeHeight == activeHeight
                && self.activeWidth == activeWidth
        }
    }

    /// Minimum required vertical overlap as a fraction of active height.
    public let minOverlapFraction: Double
    /// Minimum required vertical overlap in pixels.
    public let minOverlapPixels: Int
    /// Number of top coarse candidates passed to the 2D fine evaluation stage.
    public let topKCandidates: Int
    /// Minimum confidence required to accept a non-identical scroll shift.
    public let minConfidence: Double
    /// Mean absolute luma difference threshold below which active regions are considered identical.
    public let identicalMeanDiffThreshold: Double
    /// Fraction of highest pixel-difference outliers trimmed when scoring final confidence (e.g. 0.10 trims corner FABs & cursors).
    public let outlierTrimFraction: Double

    public init(
        minOverlapFraction: Double = 0.20,
        minOverlapPixels: Int = 24,
        topKCandidates: Int = 12,
        minConfidence: Double = 0.72,
        identicalMeanDiffThreshold: Double = 0.75,
        outlierTrimFraction: Double = 0.10
    ) {
        self.minOverlapFraction = min(0.80, max(0.05, minOverlapFraction))
        self.minOverlapPixels = max(4, minOverlapPixels)
        self.topKCandidates = max(3, min(64, topKCandidates))
        self.minConfidence = min(0.99, max(0.10, minConfidence))
        self.identicalMeanDiffThreshold = max(0.0, identicalMeanDiffThreshold)
        self.outlierTrimFraction = min(0.30, max(0.0, outlierTrimFraction))
    }

    /// Estimates downward vertical scroll displacement `deltaY >= 0` from `previous` to `current`
    /// inside the active region defined by `stickyBands`.
    public func align(
        previous: PixelBuffer,
        current: PixelBuffer,
        stickyBands: StickyBands = .zero
    ) -> StripAlignmentResult {
        align(
            previous: previous,
            current: current,
            stickyBands: stickyBands,
            predictedDeltaY: nil,
            cachedPreviousProfile: nil
        ).result
    }

    /// Estimates downward vertical scroll displacement `deltaY >= 0` from `previous` to `current`,
    /// leveraging an optional temporal motion prior (`predictedDeltaY`) and cached previous frame profile
    /// (`cachedPreviousProfile`), and returning `currentProfile` for reuse on the next frame.
    public func align(
        previous: PixelBuffer,
        current: PixelBuffer,
        stickyBands: StickyBands = .zero,
        predictedDeltaY: Int? = nil,
        cachedPreviousProfile: FrameProfileCache? = nil
    ) -> (result: StripAlignmentResult, currentProfile: FrameProfileCache?) {
        let activeV = stickyBands.activeVerticalRange(forFrameHeight: previous.height)
        let activeH = stickyBands.activeHorizontalRange(forFrameWidth: previous.width)

        guard !previous.isEmpty,
              !current.isEmpty,
              previous.width == current.width,
              previous.height == current.height,
              activeH.count >= 4,
              activeV.count >= 8 else {
            return (
                StripAlignmentResult(
                    deltaY: 0,
                    confidence: 0.0,
                    isIdenticalFrame: false,
                    matchedActiveBand: activeV
                ),
                nil
            )
        }

        let frameWidth = previous.width
        let frameHeight = previous.height
        let prevLuma = previous.toLuma8()
        let currLuma = current.toLuma8()
        let prevStride = prevLuma.bytesPerRow
        let currStride = currLuma.bytesPerRow
        let requiredPrevBytes = (frameHeight - 1) * prevStride + frameWidth
        let requiredCurrBytes = (frameHeight - 1) * currStride + frameWidth
        let activeTop = activeV.lowerBound
        let activeHeight = activeV.count
        let activeWidth = activeH.count

        return prevLuma.bytes.withUnsafeBufferPointer { prevBuf in
            currLuma.bytes.withUnsafeBufferPointer { currBuf in
                guard let prevBase = prevBuf.baseAddress,
                      let currBase = currBuf.baseAddress,
                      prevBuf.count >= requiredPrevBytes,
                      currBuf.count >= requiredCurrBytes else {
                    return (
                        StripAlignmentResult(
                            deltaY: 0,
                            confidence: 0.0,
                            isIdenticalFrame: false,
                            matchedActiveBand: activeV
                        ),
                        nil
                    )
                }

                // Step 0: Near-identical active region check (tolerant to localized blinking cursor).
                if isActiveRegionNearIdentical(
                    prevBase: prevBase,
                    prevStride: prevStride,
                    currBase: currBase,
                    currStride: currStride,
                    activeTop: activeTop,
                    activeHeight: activeHeight,
                    activeWidth: activeWidth
                ) {
                    return (
                        StripAlignmentResult(
                            deltaY: 0,
                            confidence: 1.0,
                            isIdenticalFrame: true,
                            matchedActiveBand: activeV
                        ),
                        nil
                    )
                }

                let minOverlap = max(
                    4,
                    min(
                        activeHeight / 2,
                        max(minOverlapPixels, Int(Double(activeHeight) * minOverlapFraction))
                    )
                )
                let maxSearchShift = activeHeight - minOverlap
                guard maxSearchShift >= 1 else {
                    return (
                        StripAlignmentResult(
                            deltaY: 0,
                            confidence: 0.0,
                            isIdenticalFrame: false,
                            matchedActiveBand: activeV
                        ),
                        nil
                    )
                }

                let exactStepX = max(1, activeWidth / 96)

                // Fast Path: Temporal Motion Prior — verify [pred - 1, pred, pred + 1] at exact stepY = 1
                // with integer UInt64 sums. If a sharp non-flat peak achieves >= 0.985 fullQuality,
                // return in O(1) without constructing profiles or scanning all shifts.
                if let pred = predictedDeltaY, pred >= 1, pred <= maxSearchShift {
                    let evalCenter = evaluateFineShift(
                        shift: pred,
                        prevBase: prevBase,
                        prevStride: prevStride,
                        currBase: currBase,
                        currStride: currStride,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth,
                        stepX: exactStepX,
                        stepY: 1,
                        computeTrimmedConfidence: false
                    )
                    let evalLeft: FineEvaluation? = pred > 1 ? evaluateFineShift(
                        shift: pred - 1,
                        prevBase: prevBase,
                        prevStride: prevStride,
                        currBase: currBase,
                        currStride: currStride,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth,
                        stepX: exactStepX,
                        stepY: 1,
                        computeTrimmedConfidence: false
                    ) : nil
                    let evalRight: FineEvaluation? = pred < maxSearchShift ? evaluateFineShift(
                        shift: pred + 1,
                        prevBase: prevBase,
                        prevStride: prevStride,
                        currBase: currBase,
                        currStride: currStride,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth,
                        stepX: exactStepX,
                        stepY: 1,
                        computeTrimmedConfidence: false
                    ) : nil

                    var priorWinner = evalCenter
                    if let left = evalLeft, left.rankScore > priorWinner.rankScore {
                        priorWinner = left
                    }
                    if let right = evalRight, right.rankScore > priorWinner.rankScore {
                        priorWinner = right
                    }

                    if priorWinner.fullQuality >= 0.985 && priorWinner.minStd >= 2.0 {
                        let winnerLeft: FineEvaluation?
                        let winnerRight: FineEvaluation?
                        if priorWinner.deltaY == pred {
                            winnerLeft = evalLeft
                            winnerRight = evalRight
                        } else if priorWinner.deltaY == pred - 1 {
                            winnerRight = evalCenter
                            winnerLeft = priorWinner.deltaY > 1 ? evaluateFineShift(
                                shift: priorWinner.deltaY - 1,
                                prevBase: prevBase,
                                prevStride: prevStride,
                                currBase: currBase,
                                currStride: currStride,
                                activeTop: activeTop,
                                activeHeight: activeHeight,
                                activeWidth: activeWidth,
                                stepX: exactStepX,
                                stepY: 1,
                                computeTrimmedConfidence: false
                            ) : nil
                        } else {
                            winnerLeft = evalCenter
                            winnerRight = priorWinner.deltaY < maxSearchShift ? evaluateFineShift(
                                shift: priorWinner.deltaY + 1,
                                prevBase: prevBase,
                                prevStride: prevStride,
                                currBase: currBase,
                                currStride: currStride,
                                activeTop: activeTop,
                                activeHeight: activeHeight,
                                activeWidth: activeWidth,
                                stepX: exactStepX,
                                stepY: 1,
                                computeTrimmedConfidence: false
                            ) : nil
                        }

                        let hasAtLeastOneNeighbor = (winnerLeft != nil) || (winnerRight != nil)
                        let leftStrictlyLower = winnerLeft.map { priorWinner.fullQuality - $0.fullQuality > 1e-4 } ?? true
                        let rightStrictlyLower = winnerRight.map { priorWinner.fullQuality - $0.fullQuality > 1e-4 } ?? true

                        if hasAtLeastOneNeighbor && leftStrictlyLower && rightStrictlyLower {
                            return (
                                StripAlignmentResult(
                                    deltaY: priorWinner.deltaY,
                                    confidence: priorWinner.fullQuality,
                                    isIdenticalFrame: false,
                                    matchedActiveBand: activeV
                                ),
                                nil
                            )
                        }
                    }
                }

                // Stage 1: Coarse search via cached Float32 multi-bucket 1D row profiles + 4x vertical pyramid.
                let prevProfile: FrameProfileCache
                if let cached = cachedPreviousProfile,
                   cached.matches(
                       width: frameWidth,
                       height: frameHeight,
                       activeTop: activeTop,
                       activeHeight: activeHeight,
                       activeWidth: activeWidth
                   ) {
                    prevProfile = cached
                } else {
                    prevProfile = buildFrameProfile(
                        base: prevBase,
                        stride: prevStride,
                        width: frameWidth,
                        height: frameHeight,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth
                    )
                }

                let currProfile = buildFrameProfile(
                    base: currBase,
                    stride: currStride,
                    width: frameWidth,
                    height: frameHeight,
                    activeTop: activeTop,
                    activeHeight: activeHeight,
                    activeWidth: activeWidth
                )

                let candidates = findCoarseCandidates(
                    prevProfile: prevProfile,
                    currProfile: currProfile,
                    maxSearchShift: maxSearchShift
                )

                guard !candidates.isEmpty else {
                    return (
                        StripAlignmentResult(
                            deltaY: 0,
                            confidence: 0.0,
                            isIdenticalFrame: false,
                            matchedActiveBand: activeV
                        ),
                        currProfile
                    )
                }

                // Stage 2a: Fast single-pass 2D screening across coarse candidates using integer UInt64 truncated-L1 + NCC.
                let screenStepX = max(1, activeWidth / 80)
                var screened: [FineEvaluation] = []
                screened.reserveCapacity(candidates.count)
                for shift in candidates {
                    let overlap = activeHeight - shift
                    let screenStepY = max(1, overlap / 80)
                    let eval = evaluateFineShift(
                        shift: shift,
                        prevBase: prevBase,
                        prevStride: prevStride,
                        currBase: currBase,
                        currStride: currStride,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth,
                        stepX: screenStepX,
                        stepY: screenStepY,
                        computeTrimmedConfidence: false
                    )
                    screened.append(eval)
                }

                var coarseBest = screened[0]
                for item in screened.dropFirst() {
                    if item.rankScore > coarseBest.rankScore {
                        coarseBest = item
                    }
                }

                // Stage 2b: Exact 1-row vertical resolution (`stepY = 1`) local refinement around the winner
                // so thin horizontal edges on chat bubbles and IDE code blocks lock to the exact pixel shift.
                var localShifts: [Int] = []
                localShifts.reserveCapacity(4)
                for neighbor in [coarseBest.deltaY - 1, coarseBest.deltaY, coarseBest.deltaY + 1] {
                    if neighbor >= 1 && neighbor <= maxSearchShift && !localShifts.contains(neighbor) {
                        localShifts.append(neighbor)
                    }
                }
                if !localShifts.contains(candidates[0]) {
                    localShifts.append(candidates[0])
                }

                var best = evaluateFineShift(
                    shift: localShifts[0],
                    prevBase: prevBase,
                    prevStride: prevStride,
                    currBase: currBase,
                    currStride: currStride,
                    activeTop: activeTop,
                    activeHeight: activeHeight,
                    activeWidth: activeWidth,
                    stepX: exactStepX,
                    stepY: 1,
                    computeTrimmedConfidence: false
                )
                for shift in localShifts.dropFirst() {
                    let eval = evaluateFineShift(
                        shift: shift,
                        prevBase: prevBase,
                        prevStride: prevStride,
                        currBase: currBase,
                        currStride: currStride,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth,
                        stepX: exactStepX,
                        stepY: 1,
                        computeTrimmedConfidence: false
                    )
                    if eval.rankScore > best.rankScore {
                        best = eval
                    }
                }

                // Single-pass integer outlier-trimmed confidence for the winning shift (handles corner FAB & cursor cleanly).
                let winningWithTrim = evaluateFineShift(
                    shift: best.deltaY,
                    prevBase: prevBase,
                    prevStride: prevStride,
                    currBase: currBase,
                    currStride: currStride,
                    activeTop: activeTop,
                    activeHeight: activeHeight,
                    activeWidth: activeWidth,
                    stepX: exactStepX,
                    stepY: 1,
                    computeTrimmedConfidence: true
                )
                var finalConfidence = winningWithTrim.confidenceScore

                // Ambiguity guard: compare against the strongest distant competing peak at exact vertical resolution.
                let minAmbiguousOverlap = min(best.overlap, max(minOverlap, activeHeight / 3))
                var bestDistant: FineEvaluation?
                for other in screened {
                    if abs(other.deltaY - best.deltaY) >= 4,
                       other.overlap >= minAmbiguousOverlap {
                        if let currentBestDistant = bestDistant {
                            if other.fullQuality > currentBestDistant.fullQuality {
                                bestDistant = other
                            }
                        } else {
                            bestDistant = other
                        }
                    }
                }

                if let distant = bestDistant, distant.fullQuality >= 0.80 {
                    let distantExact = evaluateFineShift(
                        shift: distant.deltaY,
                        prevBase: prevBase,
                        prevStride: prevStride,
                        currBase: currBase,
                        currStride: currStride,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth,
                        stepX: exactStepX,
                        stepY: 1,
                        computeTrimmedConfidence: false
                    )
                    if distantExact.fullQuality >= 0.85,
                       distantExact.fullQuality >= best.fullQuality - 0.025 {
                        finalConfidence = min(finalConfidence, 0.55)
                    }
                }

                // Upward-scroll guard: when a downward match is not near-exact (< 0.985 fullQuality),
                // reuse the already-built profiles in reverse order (zero profile rebuild!) to detect upward scrolls.
                if finalConfidence >= minConfidence && best.fullQuality < 0.985 {
                    let upwardCandidates = findCoarseCandidates(
                        prevProfile: currProfile,
                        currProfile: prevProfile,
                        maxSearchShift: maxSearchShift
                    )
                    var bestUpwardQuality = 0.0
                    for upShift in upwardCandidates.prefix(6) {
                        let upOverlap = activeHeight - upShift
                        let upStepY = max(1, upOverlap / 80)
                        let upEval = evaluateFineShift(
                            shift: upShift,
                            prevBase: currBase,
                            prevStride: currStride,
                            currBase: prevBase,
                            currStride: prevStride,
                            activeTop: activeTop,
                            activeHeight: activeHeight,
                            activeWidth: activeWidth,
                            stepX: screenStepX,
                            stepY: upStepY,
                            computeTrimmedConfidence: false
                        )
                        if upEval.fullQuality > bestUpwardQuality {
                            bestUpwardQuality = upEval.fullQuality
                        }
                    }
                    if bestUpwardQuality >= max(0.85, best.fullQuality + 0.04) {
                        return (
                            StripAlignmentResult(
                                deltaY: 0,
                                confidence: 0.0,
                                isIdenticalFrame: false,
                                matchedActiveBand: activeV
                            ),
                            nil
                        )
                    }
                }

                return (
                    StripAlignmentResult(
                        deltaY: best.deltaY,
                        confidence: finalConfidence,
                        isIdenticalFrame: false,
                        matchedActiveBand: activeV
                    ),
                    currProfile
                )
            }
        }
    }

    // MARK: - Private Helpers

    private struct FineEvaluation {
        let deltaY: Int
        let overlap: Int
        let fullQuality: Double
        let confidenceScore: Double
        let rankScore: Double
        let minStd: Double
    }

    private struct DiffBin {
        var count: UInt64 = 0
        var sumP: UInt64 = 0
        var sumC: UInt64 = 0
        var sumP2: UInt64 = 0
        var sumC2: UInt64 = 0
        var sumPC: UInt64 = 0
    }

    private func isActiveRegionNearIdentical(
        prevBase: UnsafePointer<UInt8>,
        prevStride: Int,
        currBase: UnsafePointer<UInt8>,
        currStride: Int,
        activeTop: Int,
        activeHeight: Int,
        activeWidth: Int
    ) -> Bool {
        let stepX = max(1, activeWidth / 180)
        let stepY = max(1, activeHeight / 180)
        let sampledColsPerRow = (activeWidth + stepX - 1) / stepX
        let sampledRowTotal = (activeHeight + stepY - 1) / stepY
        let pixelNoiseThreshold = 3
        let minChangedPixelsForRow = max(2, sampledColsPerRow / 50)

        var totalAbsDiff: Int64 = 0
        var totalChangedPixels = 0
        var changedRows = 0
        var totalSamples = 0

        var r = 0
        while r < activeHeight {
            let y = activeTop + r
            let pRow = y * prevStride
            let cRow = y * currStride
            var rowChanged = 0
            var x = 0
            while x < activeWidth {
                let d = abs(Int(prevBase[pRow + x]) - Int(currBase[cRow + x]))
                totalAbsDiff += Int64(d)
                if d > pixelNoiseThreshold {
                    rowChanged += 1
                }
                totalSamples += 1
                x += stepX
            }
            totalChangedPixels += rowChanged
            if rowChanged >= minChangedPixelsForRow {
                changedRows += 1
            }
            r += stepY
        }

        guard totalSamples > 0, sampledRowTotal > 0 else { return false }
        let meanAbsDiff = Double(totalAbsDiff) / Double(totalSamples)
        let changedPixelRatio = Double(totalChangedPixels) / Double(totalSamples)
        let changedRowRatio = Double(changedRows) / Double(sampledRowTotal)

        if meanAbsDiff <= identicalMeanDiffThreshold {
            return true
        }
        return changedPixelRatio <= 0.008 && changedRowRatio <= 0.08 && meanAbsDiff <= 2.5
    }

    /// Builds a Float32 planar multi-bucket row profile `[means(B), grads(B)]` per row plus an optional
    /// 4x vertically downsampled pyramid (`activeHeight >= 256`) for O(N/4) coarse peak discovery.
    private func buildFrameProfile(
        base: UnsafePointer<UInt8>,
        stride: Int,
        width: Int,
        height: Int,
        activeTop: Int,
        activeHeight: Int,
        activeWidth: Int
    ) -> FrameProfileCache {
        let bucketCount = min(8, max(1, activeWidth))
        let profileStepX = max(1, activeWidth / 128)
        let rowStep = max(1, activeHeight / 80)
        let rowProfileStride = bucketCount * 2
        let profileSize = activeHeight * rowProfileStride

        var bucketStarts = [Int](repeating: 0, count: bucketCount)
        var bucketEnds = [Int](repeating: 0, count: bucketCount)
        for b in 0..<bucketCount {
            let start = (b * activeWidth) / bucketCount
            let end = max(start + 1, ((b + 1) * activeWidth) / bucketCount)
            bucketStarts[b] = start
            bucketEnds[b] = min(activeWidth, end)
        }

        var bucketProfile = [Float](repeating: 0.0, count: profileSize)
        var rowMeans = [Float](repeating: 0.0, count: activeHeight)
        var rowEnergy = [Float](repeating: 0.0, count: activeHeight)
        let invBucketCount = Float(1.0) / Float(bucketCount)

        bucketProfile.withUnsafeMutableBufferPointer { profBuf in
            rowMeans.withUnsafeMutableBufferPointer { meanBuf in
                rowEnergy.withUnsafeMutableBufferPointer { engBuf in
                    guard let profPtr = profBuf.baseAddress,
                          let meanPtr = meanBuf.baseAddress,
                          let engPtr = engBuf.baseAddress else { return }

                    for r in 0..<activeHeight {
                        let y = activeTop + r
                        let rowOff = y * stride
                        let profBase = r * rowProfileStride
                        var rowGradSum: Float = 0.0
                        var rowMeanSum: Float = 0.0

                        for b in 0..<bucketCount {
                            let x0 = bucketStarts[b]
                            let x1 = bucketEnds[b]
                            var sum = Int(base[rowOff + x0])
                            var prevVal = sum
                            var gradSum = 0
                            var count = 1
                            var gradCount = 0

                            var x = x0 + profileStepX
                            while x < x1 {
                                let v = Int(base[rowOff + x])
                                sum += v
                                gradSum += abs(v - prevVal)
                                prevVal = v
                                count += 1
                                gradCount += 1
                                x += profileStepX
                            }

                            let mean = Float(sum) / Float(count)
                            let grad = gradCount > 0 ? (Float(gradSum) / Float(gradCount)) : 0.0

                            // Planar per-row layout: [m0..m_{B-1}, g0..g_{B-1}] -> 64-byte aligned SIMD8 pair when B == 8.
                            profPtr[profBase + b] = mean
                            profPtr[profBase + bucketCount + b] = grad

                            rowMeanSum += mean
                            rowGradSum += grad
                        }

                        let curRowMean = rowMeanSum * invBucketCount
                        meanPtr[r] = curRowMean
                        let refRow = max(0, r - rowStep)
                        let vertGrad: Float = r > 0 ? abs(curRowMean - meanPtr[refRow]) : 0.0
                        engPtr[r] = (rowGradSum * invBucketCount) + vertGrad
                    }
                }
            }
        }

        // Build 4x vertical pyramid when active height >= 256.
        let pyramid4Height = activeHeight >= 256 ? (activeHeight / 4) : 0
        var pyramid4: [Float] = []
        var pyramid4Energy: [Float] = []

        if pyramid4Height > 0 {
            pyramid4 = [Float](repeating: 0.0, count: pyramid4Height * rowProfileStride)
            pyramid4Energy = [Float](repeating: 0.0, count: pyramid4Height)

            bucketProfile.withUnsafeBufferPointer { srcProfBuf in
                rowEnergy.withUnsafeBufferPointer { srcEngBuf in
                    pyramid4.withUnsafeMutableBufferPointer { dstProfBuf in
                        pyramid4Energy.withUnsafeMutableBufferPointer { dstEngBuf in
                            guard let srcProf = srcProfBuf.baseAddress,
                                  let srcEng = srcEngBuf.baseAddress,
                                  let dstProf = dstProfBuf.baseAddress,
                                  let dstEng = dstEngBuf.baseAddress else { return }

                            for pr in 0..<pyramid4Height {
                                let r0 = pr * 4
                                let b0 = r0 * rowProfileStride
                                let b1 = (r0 + 1) * rowProfileStride
                                let b2 = (r0 + 2) * rowProfileStride
                                let b3 = (r0 + 3) * rowProfileStride
                                let dBase = pr * rowProfileStride

                                for k in 0..<rowProfileStride {
                                    dstProf[dBase + k] = 0.25 * (
                                        srcProf[b0 + k] + srcProf[b1 + k] + srcProf[b2 + k] + srcProf[b3 + k]
                                    )
                                }
                                dstEng[pr] = 0.25 * (srcEng[r0] + srcEng[r0 + 1] + srcEng[r0 + 2] + srcEng[r0 + 3])
                            }
                        }
                    }
                }
            }
        }

        return FrameProfileCache(
            width: width,
            height: height,
            activeTop: activeTop,
            activeHeight: activeHeight,
            activeWidth: activeWidth,
            bucketProfile: bucketProfile,
            rowEnergy: rowEnergy,
            pyramid4: pyramid4,
            pyramid4Energy: pyramid4Energy,
            bucketCount: bucketCount,
            rowProfileStride: rowProfileStride,
            rowStep: rowStep,
            pyramid4Height: pyramid4Height
        )
    }

    @inline(__always)
    private func scoreProfileShift(
        shift: Int,
        profileHeight: Int,
        rowStep: Int,
        bucketCount: Int,
        rowProfileStride: Int,
        dropWorstBucket: Bool,
        invEffectiveDivisor: Float,
        pProf: UnsafePointer<Float>,
        cProf: UnsafePointer<Float>,
        pEng: UnsafePointer<Float>,
        cEng: UnsafePointer<Float>
    ) -> Float {
        let overlap = profileHeight - shift
        guard overlap > 0 else { return Float.greatestFiniteMagnitude }

        var errSum: Float = 0.0
        var energySum: Float = 0.0
        var sampledRows = 0
        var r = 0

        if bucketCount == 8 {
            let pRaw = UnsafeRawPointer(pProf)
            let cRaw = UnsafeRawPointer(cProf)
            let half = SIMD8<Float>(repeating: 0.5)
            let cap48 = SIMD8<Float>(repeating: 48.0)

            while r < overlap {
                let pByteOff = (r + shift) * 64 // 16 Floats * 4 bytes = 64 bytes (1 cache line)
                let cByteOff = r * 64

                let pm = pRaw.loadUnaligned(fromByteOffset: pByteOff, as: SIMD8<Float>.self)
                let cm = cRaw.loadUnaligned(fromByteOffset: cByteOff, as: SIMD8<Float>.self)
                let pg = pRaw.loadUnaligned(fromByteOffset: pByteOff + 32, as: SIMD8<Float>.self)
                let cg = cRaw.loadUnaligned(fromByteOffset: cByteOff + 32, as: SIMD8<Float>.self)

                let dm = pointwiseMax(pm, cm) - pointwiseMin(pm, cm)
                let dg = pointwiseMax(pg, cg) - pointwiseMin(pg, cg)
                let raw = dm + dg * half
                let capped = pointwiseMin(raw, cap48)
                errSum += (capped.sum() - capped.max()) * invEffectiveDivisor
                energySum += pEng[r + shift] + cEng[r]
                sampledRows += 1
                r += rowStep
            }
        } else {
            while r < overlap {
                let pBaseIdx = (r + shift) * rowProfileStride
                let cBaseIdx = r * rowProfileStride

                if dropWorstBucket {
                    var rowSum: Float = 0.0
                    var maxErr: Float = 0.0
                    for b in 0..<bucketCount {
                        let dm = abs(pProf[pBaseIdx + b] - cProf[cBaseIdx + b])
                        let dg = abs(pProf[pBaseIdx + bucketCount + b] - cProf[cBaseIdx + bucketCount + b])
                        let rawErr = dm + 0.5 * dg
                        let capped: Float = rawErr < 48.0 ? rawErr : 48.0
                        rowSum += capped
                        if capped > maxErr {
                            maxErr = capped
                        }
                    }
                    errSum += (rowSum - maxErr) * invEffectiveDivisor
                } else {
                    var rowSum: Float = 0.0
                    for b in 0..<bucketCount {
                        let dm = abs(pProf[pBaseIdx + b] - cProf[cBaseIdx + b])
                        let dg = abs(pProf[pBaseIdx + bucketCount + b] - cProf[cBaseIdx + bucketCount + b])
                        let rawErr = dm + 0.5 * dg
                        rowSum += rawErr < 48.0 ? rawErr : 48.0
                    }
                    errSum += rowSum * invEffectiveDivisor
                }

                energySum += pEng[r + shift] + cEng[r]
                sampledRows += 1
                r += rowStep
            }
        }

        guard sampledRows > 0 else { return Float.greatestFiniteMagnitude }
        let meanErr = errSum / Float(sampledRows)
        let meanEnergy = energySum / Float(sampledRows * 2)
        let flatPenalty: Float = meanEnergy < 0.25 ? 25.0 : 0.0
        return meanErr + flatPenalty
    }

    private func findCoarseCandidates(
        prevProfile: FrameProfileCache,
        currProfile: FrameProfileCache,
        maxSearchShift: Int
    ) -> [Int] {
        let activeHeight = prevProfile.activeHeight
        let bucketCount = prevProfile.bucketCount
        let rowProfileStride = prevProfile.rowProfileStride
        let rowStep = prevProfile.rowStep
        let dropWorstBucket = bucketCount >= 4
        let invEffectiveDivisor = Float(1.0) / Float(dropWorstBucket ? (bucketCount - 1) : bucketCount)

        var coarseScores = [Float](repeating: Float.greatestFiniteMagnitude, count: maxSearchShift + 1)

        // Stage 1a: When activeHeight >= 256 (pyramid4Height >= 64) and search span is broad,
        // scan the 4x vertical pyramid first and expand only the top distinct pyramid peaks by [-2...+4].
        let usePyramid4 = prevProfile.pyramid4Height >= 64
            && currProfile.pyramid4Height == prevProfile.pyramid4Height
            && maxSearchShift >= 160

        var evaluateMask: [Bool] = []
        if usePyramid4 {
            let pyrH = prevProfile.pyramid4Height
            let maxPyrShift = min(pyrH - 1, maxSearchShift / 4)
            let pyrRowStep = max(1, pyrH / 80)
            var pyrScores = [Float](repeating: Float.greatestFiniteMagnitude, count: maxPyrShift + 1)

            prevProfile.pyramid4.withUnsafeBufferPointer { pPyrBuf in
                currProfile.pyramid4.withUnsafeBufferPointer { cPyrBuf in
                    prevProfile.pyramid4Energy.withUnsafeBufferPointer { pEngBuf in
                        currProfile.pyramid4Energy.withUnsafeBufferPointer { cEngBuf in
                            pyrScores.withUnsafeMutableBufferPointer { scoreBuf in
                                guard let pPyr = pPyrBuf.baseAddress,
                                      let cPyr = cPyrBuf.baseAddress,
                                      let pEng = pEngBuf.baseAddress,
                                      let cEng = cEngBuf.baseAddress,
                                      let scores = scoreBuf.baseAddress else { return }

                                for pShift in 0...maxPyrShift {
                                    scores[pShift] = scoreProfileShift(
                                        shift: pShift,
                                        profileHeight: pyrH,
                                        rowStep: pyrRowStep,
                                        bucketCount: bucketCount,
                                        rowProfileStride: rowProfileStride,
                                        dropWorstBucket: dropWorstBucket,
                                        invEffectiveDivisor: invEffectiveDivisor,
                                        pProf: pPyr,
                                        cProf: cPyr,
                                        pEng: pEng,
                                        cEng: cEng
                                    )
                                }
                            }
                        }
                    }
                }
            }

            var pyrMinima: [(shift: Int, score: Float)] = []
            pyrMinima.reserveCapacity(maxPyrShift / 2 + 2)
            for pShift in 0...maxPyrShift {
                let s = pyrScores[pShift]
                let leftOk = (pShift == 0) || (s <= pyrScores[pShift - 1])
                let rightOk = (pShift == maxPyrShift) || (s <= pyrScores[pShift + 1])
                if leftOk && rightOk {
                    pyrMinima.append((pShift, s))
                }
            }
            pyrMinima.sort { a, b in
                if a.score != b.score { return a.score < b.score }
                return a.shift < b.shift
            }

            let pyramidKeep = max(topKCandidates * 2, 24)
            var selectedPyrShifts: [Int] = []
            selectedPyrShifts.reserveCapacity(pyramidKeep)
            var seenPyr = Set<Int>()
            for item in pyrMinima.prefix(pyramidKeep) {
                if seenPyr.insert(item.shift).inserted {
                    selectedPyrShifts.append(item.shift)
                }
            }
            if selectedPyrShifts.count < pyramidKeep {
                var allPyr: [(shift: Int, score: Float)] = []
                allPyr.reserveCapacity(maxPyrShift + 1)
                for pShift in 0...maxPyrShift {
                    allPyr.append((pShift, pyrScores[pShift]))
                }
                allPyr.sort { a, b in
                    if a.score != b.score { return a.score < b.score }
                    return a.shift < b.shift
                }
                for item in allPyr {
                    if selectedPyrShifts.count >= pyramidKeep { break }
                    if seenPyr.insert(item.shift).inserted {
                        selectedPyrShifts.append(item.shift)
                    }
                }
            }

            evaluateMask = [Bool](repeating: false, count: maxSearchShift + 1)
            for pShift in selectedPyrShifts {
                let baseShift = pShift * 4
                let lo = max(1, baseShift - 2)
                let hi = min(maxSearchShift, baseShift + 4)
                if lo <= hi {
                    for s in lo...hi {
                        evaluateMask[s] = true
                    }
                }
            }
        }

        // Stage 1b: Full-resolution Float32 SIMD8 profile scoring (either restricted to expanded pyramid peaks or full scan).
        prevProfile.bucketProfile.withUnsafeBufferPointer { pProfBuf in
            currProfile.bucketProfile.withUnsafeBufferPointer { cProfBuf in
                prevProfile.rowEnergy.withUnsafeBufferPointer { pEngBuf in
                    currProfile.rowEnergy.withUnsafeBufferPointer { cEngBuf in
                        coarseScores.withUnsafeMutableBufferPointer { scoreBuf in
                            guard let pProf = pProfBuf.baseAddress,
                                  let cProf = cProfBuf.baseAddress,
                                  let pEng = pEngBuf.baseAddress,
                                  let cEng = cEngBuf.baseAddress,
                                  let scores = scoreBuf.baseAddress else { return }

                            if usePyramid4 {
                                for shift in 1...maxSearchShift where evaluateMask[shift] {
                                    scores[shift] = scoreProfileShift(
                                        shift: shift,
                                        profileHeight: activeHeight,
                                        rowStep: rowStep,
                                        bucketCount: bucketCount,
                                        rowProfileStride: rowProfileStride,
                                        dropWorstBucket: dropWorstBucket,
                                        invEffectiveDivisor: invEffectiveDivisor,
                                        pProf: pProf,
                                        cProf: cProf,
                                        pEng: pEng,
                                        cEng: cEng
                                    )
                                }
                            } else {
                                for shift in 1...maxSearchShift {
                                    scores[shift] = scoreProfileShift(
                                        shift: shift,
                                        profileHeight: activeHeight,
                                        rowStep: rowStep,
                                        bucketCount: bucketCount,
                                        rowProfileStride: rowProfileStride,
                                        dropWorstBucket: dropWorstBucket,
                                        invEffectiveDivisor: invEffectiveDivisor,
                                        pProf: pProf,
                                        cProf: cProf,
                                        pEng: pEng,
                                        cEng: cEng
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        // Collect local minima first so candidates span distinct alignment hypotheses.
        var localMinima: [(shift: Int, score: Float)] = []
        for shift in 1...maxSearchShift {
            let s = coarseScores[shift]
            guard s < Float.greatestFiniteMagnitude else { continue }
            let leftOk = (shift == 1) || (s <= coarseScores[shift - 1])
            let rightOk = (shift == maxSearchShift) || (s <= coarseScores[shift + 1])
            if leftOk && rightOk {
                localMinima.append((shift, s))
            }
        }
        localMinima.sort { a, b in
            if a.score != b.score { return a.score < b.score }
            return a.shift < b.shift
        }

        var selectedSet = Set<Int>()
        var selected: [Int] = []
        selected.reserveCapacity(topKCandidates + 4)

        for item in localMinima.prefix(topKCandidates) {
            if selectedSet.insert(item.shift).inserted {
                selected.append(item.shift)
            }
        }

        // Include +/- 1 around the top 2 local minima to recover exact shifts when rowStep > 1.
        for item in localMinima.prefix(2) {
            for neighbor in [item.shift - 1, item.shift + 1] {
                if neighbor >= 1, neighbor <= maxSearchShift, selectedSet.insert(neighbor).inserted {
                    selected.append(neighbor)
                }
            }
        }

        // Fill remaining slots with lowest global coarse scores if local minima were sparse.
        if selected.count < topKCandidates {
            var allShifts: [(shift: Int, score: Float)] = []
            allShifts.reserveCapacity(usePyramid4 ? (topKCandidates * 12) : maxSearchShift)
            for shift in 1...maxSearchShift {
                let s = coarseScores[shift]
                if s < Float.greatestFiniteMagnitude {
                    allShifts.append((shift, s))
                }
            }
            allShifts.sort { a, b in
                if a.score != b.score { return a.score < b.score }
                return a.shift < b.shift
            }
            for item in allShifts {
                if selected.count >= topKCandidates { break }
                if selectedSet.insert(item.shift).inserted {
                    selected.append(item.shift)
                }
            }
        }

        return selected
    }

    private func evaluateFineShift(
        shift: Int,
        prevBase: UnsafePointer<UInt8>,
        prevStride: Int,
        currBase: UnsafePointer<UInt8>,
        currStride: Int,
        activeTop: Int,
        activeHeight: Int,
        activeWidth: Int,
        stepX: Int,
        stepY: Int,
        computeTrimmedConfidence: Bool
    ) -> FineEvaluation {
        let overlap = activeHeight - shift
        var sampleCount = 0

        if computeTrimmedConfidence {
            // Single-pass exact UInt64 accumulation binned by |p - c| (0...255), avoiding a second
            // image scan when computing outlier-trimmed confidence.
            var bins = [DiffBin](repeating: DiffBin(), count: 256)
            var maxDiff = 0

            bins.withUnsafeMutableBufferPointer { binBuf in
                guard let binPtr = binBuf.baseAddress else { return }
                var r = 0
                while r < overlap {
                    let pRowOff = (activeTop + shift + r) * prevStride
                    let cRowOff = (activeTop + r) * currStride
                    var x = 0
                    while x < activeWidth {
                        let p = UInt64(prevBase[pRowOff + x])
                        let c = UInt64(currBase[cRowOff + x])
                        let d = Int(p >= c ? (p &- c) : (c &- p))
                        binPtr[d].count &+= 1
                        binPtr[d].sumP &+= p
                        binPtr[d].sumC &+= c
                        binPtr[d].sumP2 &+= p &* p
                        binPtr[d].sumC2 &+= c &* c
                        binPtr[d].sumPC &+= p &* c
                        if d > maxDiff {
                            maxDiff = d
                        }
                        sampleCount += 1
                        x += stepX
                    }
                    r += stepY
                }
            }

            guard sampleCount >= 4 else {
                return FineEvaluation(
                    deltaY: shift,
                    overlap: overlap,
                    fullQuality: 0.0,
                    confidenceScore: 0.0,
                    rankScore: 0.0,
                    minStd: 0.0
                )
            }

            var truncatedDiffSum: UInt64 = 0
            var fullSumP: UInt64 = 0
            var fullSumC: UInt64 = 0
            var fullSumP2: UInt64 = 0
            var fullSumC2: UInt64 = 0
            var fullSumPC: UInt64 = 0

            for d in 0...maxDiff {
                let b = bins[d]
                if b.count == 0 { continue }
                truncatedDiffSum &+= b.count &* UInt64(d < 32 ? d : 32)
                fullSumP &+= b.sumP
                fullSumC &+= b.sumC
                fullSumP2 &+= b.sumP2
                fullSumC2 &+= b.sumC2
                fullSumPC &+= b.sumPC
            }

            let meanTruncatedSAD = Double(truncatedDiffSum) / Double(sampleCount)
            let fullMetric = combinedQualityScore(
                meanSAD: meanTruncatedSAD,
                sumP: Double(fullSumP),
                sumC: Double(fullSumC),
                sumP2: Double(fullSumP2),
                sumC2: Double(fullSumC2),
                sumPC: Double(fullSumPC),
                count: sampleCount
            )
            let fullQuality = fullMetric.quality
            var confidenceScore = fullQuality

            if outlierTrimFraction > 0.0 {
                let keepCount = max(1, Int((Double(sampleCount) * (1.0 - outlierTrimFraction)).rounded(.down)))
                var remaining = UInt64(keepCount)
                var trimmedDiffSum: UInt64 = 0
                var outlierCutoff = maxDiff

                for d in 0...maxDiff {
                    let countInBin = bins[d].count
                    if countInBin == 0 { continue }
                    if countInBin >= remaining {
                        trimmedDiffSum &+= remaining &* UInt64(d)
                        outlierCutoff = d
                        remaining = 0
                        break
                    } else {
                        trimmedDiffSum &+= countInBin &* UInt64(d)
                        remaining &-= countInBin
                    }
                }

                let trimmedMeanSAD = Double(trimmedDiffSum) / Double(keepCount)
                let inlierGate = max(outlierCutoff, 4)

                var inlierSumP = fullSumP
                var inlierSumC = fullSumC
                var inlierSumP2 = fullSumP2
                var inlierSumC2 = fullSumC2
                var inlierSumPC = fullSumPC
                var inlierCount = sampleCount

                if maxDiff > inlierGate {
                    inlierSumP = 0
                    inlierSumC = 0
                    inlierSumP2 = 0
                    inlierSumC2 = 0
                    inlierSumPC = 0
                    var inlierCount64: UInt64 = 0
                    let limit = min(maxDiff, inlierGate)
                    for d in 0...limit {
                        let b = bins[d]
                        if b.count == 0 { continue }
                        inlierCount64 &+= b.count
                        inlierSumP &+= b.sumP
                        inlierSumC &+= b.sumC
                        inlierSumP2 &+= b.sumP2
                        inlierSumC2 &+= b.sumC2
                        inlierSumPC &+= b.sumPC
                    }
                    inlierCount = Int(inlierCount64)
                }

                if inlierCount >= 4 {
                    let trimmedMetric = combinedQualityScore(
                        meanSAD: trimmedMeanSAD,
                        sumP: Double(inlierSumP),
                        sumC: Double(inlierSumC),
                        sumP2: Double(inlierSumP2),
                        sumC2: Double(inlierSumC2),
                        sumPC: Double(inlierSumPC),
                        count: inlierCount
                    )
                    confidenceScore = max(fullQuality, trimmedMetric.quality)
                }
            }

            let rankScore = fullQuality - 0.0005 * (Double(shift) / Double(activeHeight))
            return FineEvaluation(
                deltaY: shift,
                overlap: overlap,
                fullQuality: fullQuality,
                confidenceScore: confidenceScore,
                rankScore: rankScore,
                minStd: fullMetric.minStd
            )
        }

        // Fast pure-register integer UInt64 screening/refinement pass (zero heap allocations, zero Double casts).
        var truncatedDiffSum: UInt64 = 0
        var fullSumP: UInt64 = 0
        var fullSumC: UInt64 = 0
        var fullSumP2: UInt64 = 0
        var fullSumC2: UInt64 = 0
        var fullSumPC: UInt64 = 0

        var r = 0
        while r < overlap {
            let pRowOff = (activeTop + shift + r) * prevStride
            let cRowOff = (activeTop + r) * currStride
            var x = 0
            while x < activeWidth {
                let p = UInt64(prevBase[pRowOff + x])
                let c = UInt64(currBase[cRowOff + x])
                let d = p >= c ? (p &- c) : (c &- p)
                truncatedDiffSum &+= (d < 32 ? d : 32)
                fullSumP &+= p
                fullSumC &+= c
                fullSumP2 &+= p &* p
                fullSumC2 &+= c &* c
                fullSumPC &+= p &* c
                sampleCount += 1
                x += stepX
            }
            r += stepY
        }

        guard sampleCount >= 4 else {
            return FineEvaluation(
                deltaY: shift,
                overlap: overlap,
                fullQuality: 0.0,
                confidenceScore: 0.0,
                rankScore: 0.0,
                minStd: 0.0
            )
        }

        let meanTruncatedSAD = Double(truncatedDiffSum) / Double(sampleCount)
        let fullMetric = combinedQualityScore(
            meanSAD: meanTruncatedSAD,
            sumP: Double(fullSumP),
            sumC: Double(fullSumC),
            sumP2: Double(fullSumP2),
            sumC2: Double(fullSumC2),
            sumPC: Double(fullSumPC),
            count: sampleCount
        )
        let fullQuality = fullMetric.quality
        let rankScore = fullQuality - 0.0005 * (Double(shift) / Double(activeHeight))
        return FineEvaluation(
            deltaY: shift,
            overlap: overlap,
            fullQuality: fullQuality,
            confidenceScore: fullQuality,
            rankScore: rankScore,
            minStd: fullMetric.minStd
        )
    }

    private func combinedQualityScore(
        meanSAD: Double,
        sumP: Double,
        sumC: Double,
        sumP2: Double,
        sumC2: Double,
        sumPC: Double,
        count: Int
    ) -> (quality: Double, minStd: Double) {
        let invM = 1.0 / Double(count)
        let meanP = sumP * invM
        let meanC = sumC * invM
        let varP = max(0.0, sumP2 * invM - meanP * meanP)
        let varC = max(0.0, sumC2 * invM - meanC * meanC)
        let cov = sumPC * invM - meanP * meanC
        let stdP = sqrt(varP)
        let stdC = sqrt(varC)
        let minStd = min(stdP, stdC)
        let maxStd = max(stdP, stdC)

        let sadScale = min(32.0, max(4.0, 2.5 * maxStd))
        let sadScore = max(0.0, 1.0 - meanSAD / sadScale)

        let rawScore: Double
        if minStd < 1.5 {
            rawScore = min(0.35, sadScore * 0.35)
        } else {
            let denom = stdP * stdC
            let ncc = denom > 1e-6 ? max(-1.0, min(1.0, cov / denom)) : 0.0
            let nccWeight = min(1.0, max(0.0, (minStd - 2.0) / 10.0))
            let wNCC = 0.65 * nccWeight
            let wSAD = 1.0 - wNCC
            rawScore = wNCC * max(0.0, ncc) + wSAD * sadScore
        }
        return (min(1.0, max(0.0, rawScore)), minStd)
    }
}
