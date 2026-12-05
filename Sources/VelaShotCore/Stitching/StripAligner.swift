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
        let activeV = stickyBands.activeVerticalRange(forFrameHeight: previous.height)
        let activeH = stickyBands.activeHorizontalRange(forFrameWidth: previous.width)

        guard !previous.isEmpty,
              !current.isEmpty,
              previous.width == current.width,
              previous.height == current.height,
              activeH.count >= 4,
              activeV.count >= 8 else {
            return StripAlignmentResult(
                deltaY: 0,
                confidence: 0.0,
                isIdenticalFrame: false,
                matchedActiveBand: activeV
            )
        }

        let prevLuma = previous.toLuma8()
        let currLuma = current.toLuma8()
        let prevStride = prevLuma.bytesPerRow
        let currStride = currLuma.bytesPerRow
        let activeTop = activeV.lowerBound
        let activeHeight = activeV.count
        let activeWidth = activeH.count

        return prevLuma.bytes.withUnsafeBufferPointer { prevBuf in
            currLuma.bytes.withUnsafeBufferPointer { currBuf in
                guard let prevBase = prevBuf.baseAddress,
                      let currBase = currBuf.baseAddress else {
                    return StripAlignmentResult(
                        deltaY: 0,
                        confidence: 0.0,
                        isIdenticalFrame: false,
                        matchedActiveBand: activeV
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
                    return StripAlignmentResult(
                        deltaY: 0,
                        confidence: 1.0,
                        isIdenticalFrame: true,
                        matchedActiveBand: activeV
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
                    return StripAlignmentResult(
                        deltaY: 0,
                        confidence: 0.0,
                        isIdenticalFrame: false,
                        matchedActiveBand: activeV
                    )
                }

                // Stage 1: Coarse search via multi-bucket 1D row profiles (mean + horizontal gradient energy).
                let candidates = findCoarseCandidates(
                    prevBase: prevBase,
                    prevStride: prevStride,
                    currBase: currBase,
                    currStride: currStride,
                    activeTop: activeTop,
                    activeHeight: activeHeight,
                    activeWidth: activeWidth,
                    maxSearchShift: maxSearchShift
                )

                guard !candidates.isEmpty else {
                    return StripAlignmentResult(
                        deltaY: 0,
                        confidence: 0.0,
                        isIdenticalFrame: false,
                        matchedActiveBand: activeV
                    )
                }

                // Stage 2a: Fast single-pass 2D screening across coarse candidates using 100%-pixel truncated-L1 + NCC.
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
                let exactStepX = max(1, activeWidth / 96)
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

                // Compute outlier-trimmed confidence only for the winning shift (handles corner FAB & cursor cleanly).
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
                // check if swapping previous/current reveals a significantly stronger upward scroll match.
                if finalConfidence >= minConfidence && best.fullQuality < 0.985 {
                    let upwardCandidates = findCoarseCandidates(
                        prevBase: currBase,
                        prevStride: currStride,
                        currBase: prevBase,
                        currStride: prevStride,
                        activeTop: activeTop,
                        activeHeight: activeHeight,
                        activeWidth: activeWidth,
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
                        return StripAlignmentResult(
                            deltaY: 0,
                            confidence: 0.0,
                            isIdenticalFrame: false,
                            matchedActiveBand: activeV
                        )
                    }
                }

                return StripAlignmentResult(
                    deltaY: best.deltaY,
                    confidence: finalConfidence,
                    isIdenticalFrame: false,
                    matchedActiveBand: activeV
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

    private func findCoarseCandidates(
        prevBase: UnsafePointer<UInt8>,
        prevStride: Int,
        currBase: UnsafePointer<UInt8>,
        currStride: Int,
        activeTop: Int,
        activeHeight: Int,
        activeWidth: Int,
        maxSearchShift: Int
    ) -> [Int] {
        let bucketCount = min(8, max(1, activeWidth))
        let dropWorstBucket = bucketCount >= 4
        let effectiveBucketDivisor = Double(dropWorstBucket ? (bucketCount - 1) : bucketCount)
        let profileStepX = max(1, activeWidth / 128)

        var bucketStarts = [Int](repeating: 0, count: bucketCount)
        var bucketEnds = [Int](repeating: 0, count: bucketCount)
        for b in 0..<bucketCount {
            let start = (b * activeWidth) / bucketCount
            let end = max(start + 1, ((b + 1) * activeWidth) / bucketCount)
            bucketStarts[b] = start
            bucketEnds[b] = min(activeWidth, end)
        }

        // Interleaved (mean, horizontalGrad) profiles for cache locality and zero bounds-check inner loops.
        let rowStep = max(1, activeHeight / 80)
        let rowProfileStride = bucketCount * 2
        let profileSize = activeHeight * rowProfileStride
        var prevProfile = [Double](repeating: 0.0, count: profileSize)
        var currProfile = [Double](repeating: 0.0, count: profileSize)
        var pRowMeans = [Double](repeating: 0.0, count: activeHeight)
        var cRowMeans = [Double](repeating: 0.0, count: activeHeight)
        var pEnergy = [Double](repeating: 0.0, count: activeHeight)
        var cEnergy = [Double](repeating: 0.0, count: activeHeight)

        let invBucketCount = 1.0 / Double(bucketCount)

        prevProfile.withUnsafeMutableBufferPointer { pProfBuf in
            currProfile.withUnsafeMutableBufferPointer { cProfBuf in
                guard let pProf = pProfBuf.baseAddress,
                      let cProf = cProfBuf.baseAddress else { return }

                for r in 0..<activeHeight {
                    let y = activeTop + r
                    let pRowOff = y * prevStride
                    let cRowOff = y * currStride
                    let profBase = r * rowProfileStride
                    var pRowGradSum = 0.0
                    var cRowGradSum = 0.0
                    var pRowMeanSum = 0.0
                    var cRowMeanSum = 0.0

                    for b in 0..<bucketCount {
                        let x0 = bucketStarts[b]
                        let x1 = bucketEnds[b]
                        var pSum = Int(prevBase[pRowOff + x0])
                        var cSum = Int(currBase[cRowOff + x0])
                        var prevP = pSum
                        var prevC = cSum
                        var pGSum = 0
                        var cGSum = 0
                        var count = 1
                        var gradCount = 0

                        var x = x0 + profileStepX
                        while x < x1 {
                            let pv = Int(prevBase[pRowOff + x])
                            let cv = Int(currBase[cRowOff + x])
                            pSum += pv
                            cSum += cv
                            pGSum += abs(pv - prevP)
                            cGSum += abs(cv - prevC)
                            prevP = pv
                            prevC = cv
                            count += 1
                            gradCount += 1
                            x += profileStepX
                        }

                        let invLen = 1.0 / Double(count)
                        let invGradLen = gradCount > 0 ? (1.0 / Double(gradCount)) : 0.0
                        let pm = Double(pSum) * invLen
                        let cm = Double(cSum) * invLen
                        let pg = Double(pGSum) * invGradLen
                        let cg = Double(cGSum) * invGradLen

                        let bOff = profBase + b * 2
                        pProf[bOff] = pm
                        pProf[bOff + 1] = pg
                        cProf[bOff] = cm
                        cProf[bOff + 1] = cg

                        pRowGradSum += pg
                        cRowGradSum += cg
                        pRowMeanSum += pm
                        cRowMeanSum += cm
                    }

                    let pCurRowMean = pRowMeanSum * invBucketCount
                    let cCurRowMean = cRowMeanSum * invBucketCount
                    pRowMeans[r] = pCurRowMean
                    cRowMeans[r] = cCurRowMean
                    let refRow = max(0, r - rowStep)
                    let pVertGrad = r > 0 ? abs(pCurRowMean - pRowMeans[refRow]) : 0.0
                    let cVertGrad = r > 0 ? abs(cCurRowMean - cRowMeans[refRow]) : 0.0

                    pEnergy[r] = (pRowGradSum * invBucketCount) + pVertGrad
                    cEnergy[r] = (cRowGradSum * invBucketCount) + cVertGrad
                }
            }
        }

        var coarseScores = [Double](repeating: Double.greatestFiniteMagnitude, count: maxSearchShift + 1)

        prevProfile.withUnsafeBufferPointer { pProfBuf in
            currProfile.withUnsafeBufferPointer { cProfBuf in
                pEnergy.withUnsafeBufferPointer { pEngBuf in
                    cEnergy.withUnsafeBufferPointer { cEngBuf in
                        coarseScores.withUnsafeMutableBufferPointer { scoreBuf in
                            guard let pProf = pProfBuf.baseAddress,
                                  let cProf = cProfBuf.baseAddress,
                                  let pEng = pEngBuf.baseAddress,
                                  let cEng = cEngBuf.baseAddress,
                                  let scores = scoreBuf.baseAddress else { return }

                            for shift in 1...maxSearchShift {
                                let overlap = activeHeight - shift
                                var errSum = 0.0
                                var energySum = 0.0
                                var sampledRows = 0
                                var r = 0

                                while r < overlap {
                                    let pBaseIdx = (r + shift) * rowProfileStride
                                    let cBaseIdx = r * rowProfileStride

                                    if dropWorstBucket {
                                        var rowSum = 0.0
                                        var maxErr = 0.0
                                        var b = 0
                                        while b < rowProfileStride {
                                            let rawErr = abs(pProf[pBaseIdx + b] - cProf[cBaseIdx + b])
                                                + 0.5 * abs(pProf[pBaseIdx + b + 1] - cProf[cBaseIdx + b + 1])
                                            let capped = rawErr < 48.0 ? rawErr : 48.0
                                            rowSum += capped
                                            if capped > maxErr {
                                                maxErr = capped
                                            }
                                            b += 2
                                        }
                                        errSum += (rowSum - maxErr) / effectiveBucketDivisor
                                    } else {
                                        var rowSum = 0.0
                                        var b = 0
                                        while b < rowProfileStride {
                                            let rawErr = abs(pProf[pBaseIdx + b] - cProf[cBaseIdx + b])
                                                + 0.5 * abs(pProf[pBaseIdx + b + 1] - cProf[cBaseIdx + b + 1])
                                            rowSum += rawErr < 48.0 ? rawErr : 48.0
                                            b += 2
                                        }
                                        errSum += rowSum / effectiveBucketDivisor
                                    }

                                    energySum += pEng[r + shift] + cEng[r]
                                    sampledRows += 1
                                    r += rowStep
                                }

                                guard sampledRows > 0 else { continue }
                                let meanErr = errSum / Double(sampledRows)
                                let meanEnergy = energySum / Double(sampledRows * 2)
                                let flatPenalty = meanEnergy < 0.25 ? 25.0 : 0.0
                                scores[shift] = meanErr + flatPenalty
                            }
                        }
                    }
                }
            }
        }

        // Collect local minima first so candidates span distinct alignment hypotheses.
        var localMinima: [(shift: Int, score: Double)] = []
        for shift in 1...maxSearchShift {
            let s = coarseScores[shift]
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
            var allShifts: [(shift: Int, score: Double)] = []
            allShifts.reserveCapacity(maxSearchShift)
            for shift in 1...maxSearchShift {
                allShifts.append((shift, coarseScores[shift]))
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
        var maxDiff = 0
        var truncatedDiffSum: Int64 = 0

        var fullSumP = 0.0
        var fullSumC = 0.0
        var fullSumP2 = 0.0
        var fullSumC2 = 0.0
        var fullSumPC = 0.0

        var hist = computeTrimmedConfidence ? [Int](repeating: 0, count: 256) : []

        if computeTrimmedConfidence {
            hist.withUnsafeMutableBufferPointer { histBuf in
                guard let histPtr = histBuf.baseAddress else { return }
                var r = 0
                while r < overlap {
                    let pRowOff = (activeTop + shift + r) * prevStride
                    let cRowOff = (activeTop + r) * currStride
                    var x = 0
                    while x < activeWidth {
                        let p = Int(prevBase[pRowOff + x])
                        let c = Int(currBase[cRowOff + x])
                        let d = abs(p - c)
                        histPtr[d] += 1
                        truncatedDiffSum += Int64(d < 32 ? d : 32)
                        if d > maxDiff {
                            maxDiff = d
                        }

                        let pf = Double(p)
                        let cf = Double(c)
                        fullSumP += pf
                        fullSumC += cf
                        fullSumP2 += pf * pf
                        fullSumC2 += cf * cf
                        fullSumPC += pf * cf

                        sampleCount += 1
                        x += stepX
                    }
                    r += stepY
                }
            }
        } else {
            var r = 0
            while r < overlap {
                let pRowOff = (activeTop + shift + r) * prevStride
                let cRowOff = (activeTop + r) * currStride
                var x = 0
                while x < activeWidth {
                    let p = Int(prevBase[pRowOff + x])
                    let c = Int(currBase[cRowOff + x])
                    let d = abs(p - c)
                    truncatedDiffSum += Int64(d < 32 ? d : 32)

                    let pf = Double(p)
                    let cf = Double(c)
                    fullSumP += pf
                    fullSumC += cf
                    fullSumP2 += pf * pf
                    fullSumC2 += cf * cf
                    fullSumPC += pf * cf

                    sampleCount += 1
                    x += stepX
                }
                r += stepY
            }
        }

        guard sampleCount >= 4 else {
            return FineEvaluation(deltaY: shift, overlap: overlap, fullQuality: 0.0, confidenceScore: 0.0, rankScore: 0.0)
        }

        // 100%-pixel truncated-L1 + full NCC score used for shift ranking (never blinds 1px horizontal edges).
        let meanTruncatedSAD = Double(truncatedDiffSum) / Double(sampleCount)
        let fullQuality = combinedQualityScore(
            meanSAD: meanTruncatedSAD,
            sumP: fullSumP,
            sumC: fullSumC,
            sumP2: fullSumP2,
            sumC2: fullSumC2,
            sumPC: fullSumPC,
            count: sampleCount
        )

        var confidenceScore = fullQuality

        // Outlier-trimmed confidence evaluation (only executed for the winning shift).
        if computeTrimmedConfidence && outlierTrimFraction > 0.0 {
            let keepCount = max(1, Int((Double(sampleCount) * (1.0 - outlierTrimFraction)).rounded(.down)))
            var remaining = keepCount
            var trimmedDiffSum: Int64 = 0
            var outlierCutoff = 255

            for d in 0..<256 {
                let countInBin = hist[d]
                if countInBin == 0 { continue }
                if countInBin >= remaining {
                    trimmedDiffSum += Int64(remaining) * Int64(d)
                    outlierCutoff = d
                    remaining = 0
                    break
                } else {
                    trimmedDiffSum += Int64(countInBin) * Int64(d)
                    remaining -= countInBin
                }
            }

            let trimmedMeanSAD = Double(trimmedDiffSum) / Double(keepCount)
            let inlierGate = max(outlierCutoff, 4)

            var sumP = fullSumP
            var sumC = fullSumC
            var sumP2 = fullSumP2
            var sumC2 = fullSumC2
            var sumPC = fullSumPC
            var inlierCount = sampleCount

            if maxDiff > inlierGate {
                sumP = 0.0
                sumC = 0.0
                sumP2 = 0.0
                sumC2 = 0.0
                sumPC = 0.0
                inlierCount = 0

                var r2 = 0
                while r2 < overlap {
                    let pRowOff = (activeTop + shift + r2) * prevStride
                    let cRowOff = (activeTop + r2) * currStride
                    var x2 = 0
                    while x2 < activeWidth {
                        let p = Int(prevBase[pRowOff + x2])
                        let c = Int(currBase[cRowOff + x2])
                        if abs(p - c) <= inlierGate {
                            let pf = Double(p)
                            let cf = Double(c)
                            sumP += pf
                            sumC += cf
                            sumP2 += pf * pf
                            sumC2 += cf * cf
                            sumPC += pf * cf
                            inlierCount += 1
                        }
                        x2 += stepX
                    }
                    r2 += stepY
                }
            }

            if inlierCount >= 4 {
                let trimmedQuality = combinedQualityScore(
                    meanSAD: trimmedMeanSAD,
                    sumP: sumP,
                    sumC: sumC,
                    sumP2: sumP2,
                    sumC2: sumC2,
                    sumPC: sumPC,
                    count: inlierCount
                )
                confidenceScore = max(fullQuality, trimmedQuality)
            }
        }

        let rankScore = fullQuality - 0.0005 * (Double(shift) / Double(activeHeight))
        return FineEvaluation(
            deltaY: shift,
            overlap: overlap,
            fullQuality: fullQuality,
            confidenceScore: confidenceScore,
            rankScore: rankScore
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
    ) -> Double {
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
        return min(1.0, max(0.0, rawScore))
    }
}
