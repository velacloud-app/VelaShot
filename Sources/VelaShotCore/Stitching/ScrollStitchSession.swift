import Foundation

/// An append-only image slice retained by `ScrollStitchSession` to achieve O(N) memory and composition time.
public struct StitchedStrip: Equatable, Sendable {
    public let pixels: PixelBuffer
    public let sourceFrameIndex: Int
    public let globalYOffset: Int

    public var width: Int { pixels.width }
    public var height: Int { pixels.height }
    public var byteCount: Int { pixels.byteCount }

    public init(pixels: PixelBuffer, sourceFrameIndex: Int, globalYOffset: Int) {
        self.pixels = pixels
        self.sourceFrameIndex = sourceFrameIndex
        self.globalYOffset = globalYOffset
    }
}

/// Terminal stop reason reported by `ScrollStitchSession` when capture should conclude.
public enum ScrollStitchStopReason: String, Codable, Equatable, Hashable, Sendable {
    case userFinished
    case bottomReached
    case maxHeightReached
    case maxFramesReached
    case maxMemoryReached
}

/// Live stitching telemetry snapshot emitted after each frame or progress query.
public struct ScrollStitchProgress: Equatable, Sendable {
    public let frameCount: Int
    public let acceptedStripCount: Int
    public let totalHeightPixels: Int
    public let estimatedMemoryBytes: Int
    public let detectedStickyTop: Int
    public let detectedStickyBottom: Int
    public let lastDeltaY: Int
    public let lastConfidence: Double
    public let shouldStopReason: ScrollStitchStopReason?
    public let lowConfidenceWarning: Bool

    public init(
        frameCount: Int,
        acceptedStripCount: Int,
        totalHeightPixels: Int,
        estimatedMemoryBytes: Int,
        detectedStickyTop: Int,
        detectedStickyBottom: Int,
        lastDeltaY: Int,
        lastConfidence: Double,
        shouldStopReason: ScrollStitchStopReason?,
        lowConfidenceWarning: Bool
    ) {
        self.frameCount = frameCount
        self.acceptedStripCount = acceptedStripCount
        self.totalHeightPixels = totalHeightPixels
        self.estimatedMemoryBytes = estimatedMemoryBytes
        self.detectedStickyTop = detectedStickyTop
        self.detectedStickyBottom = detectedStickyBottom
        self.lastDeltaY = lastDeltaY
        self.lastConfidence = lastConfidence
        self.shouldStopReason = shouldStopReason
        self.lowConfidenceWarning = lowConfidenceWarning
    }
}

/// Append-only incremental scrolling screenshot stitcher.
///
/// Retains only newly scrolled active strips `[activeBottom - deltaY ..< activeBottom]` per frame,
/// preserving the first frame's sticky header once at the top and appending the last frame's sticky
/// footer once during `composeFinalImage(trimTopPixels:trimBottomPixels:)`.
public final class ScrollStitchSession {
    public let config: ScrollCaptureConfig
    public let stickyDetector: StickyBandDetector
    public let aligner: StripAligner

    /// Append-only strips covering the stitched header and active body (excluding the trailing sticky footer).
    public private(set) var strips: [StitchedStrip] = []

    /// Current locked sticky bands refined across accepted scrolling frames.
    public var detectedStickyBands: StickyBands {
        StickyBands(
            topHeight: lockedStickyTop,
            bottomHeight: lockedStickyBottom,
            rightScrollbarWidth: lockedRightScrollbarWidth
        )
    }

    private var frameWidth: Int = 0
    private var frameHeight: Int = 0
    private var frameFormat: PixelFormat = .rgba8
    private var tightRowBytes: Int = 0

    private var frameCount: Int = 0
    private var stitchedBodyHeight: Int = 0
    private var stripBytesTotal: Int = 0

    private var lastFrame: PixelBuffer?
    private var lastFrameLuma: PixelBuffer?

    private var hasLockedStickyBands: Bool = false
    private var lockedStickyTop: Int = 0
    private var lockedStickyBottom: Int = 0
    private var lockedRightScrollbarWidth: Int = 0
    private var committedActiveBottom: Int = 0

    private var consecutiveIdenticalFrames: Int = 0
    private var lastDeltaY: Int = 0
    private var lastConfidence: Double = 1.0
    private var shouldStopReason: ScrollStitchStopReason?
    private var lowConfidenceWarning: Bool = false

    public init(
        config: ScrollCaptureConfig = ScrollCaptureConfig(),
        stickyDetector: StickyBandDetector = StickyBandDetector(),
        aligner: StripAligner = StripAligner()
    ) {
        self.config = config
        self.stickyDetector = stickyDetector
        self.aligner = aligner
    }

    /// Resets the session to a clean empty state so it can be reused for a new capture.
    public func reset() {
        strips.removeAll(keepingCapacity: false)
        frameWidth = 0
        frameHeight = 0
        frameFormat = .rgba8
        tightRowBytes = 0
        frameCount = 0
        stitchedBodyHeight = 0
        stripBytesTotal = 0
        lastFrame = nil
        lastFrameLuma = nil
        hasLockedStickyBands = false
        lockedStickyTop = 0
        lockedStickyBottom = 0
        lockedRightScrollbarWidth = 0
        committedActiveBottom = 0
        consecutiveIdenticalFrames = 0
        lastDeltaY = 0
        lastConfidence = 1.0
        shouldStopReason = nil
        lowConfidenceWarning = false
    }

    /// Marks the session as finished by explicit user action (if not already stopped by a guardrail).
    @discardableResult
    public func markUserFinished() -> ScrollStitchProgress {
        if shouldStopReason == nil {
            shouldStopReason = .userFinished
        }
        return currentProgress()
    }

    /// Returns the current live progress snapshot without mutating session state.
    public func currentProgress() -> ScrollStitchProgress {
        let footerHeight = trailingFooterHeight
        let totalHeight = stitchedBodyHeight + footerHeight
        let totalBytes = retainedTotalBytes
        return ScrollStitchProgress(
            frameCount: frameCount,
            acceptedStripCount: strips.count,
            totalHeightPixels: totalHeight,
            estimatedMemoryBytes: totalBytes,
            detectedStickyTop: lockedStickyTop,
            detectedStickyBottom: lockedStickyBottom,
            lastDeltaY: lastDeltaY,
            lastConfidence: lastConfidence,
            shouldStopReason: shouldStopReason,
            lowConfidenceWarning: lowConfidenceWarning
        )
    }

    /// Processes a new captured viewport frame and incrementally appends any newly scrolled strip.
    ///
    /// Empty frames, mismatched dimensions/formats, and frames arriving after a stop reason are ignored safely.
    @discardableResult
    public func appendFrame(_ frame: PixelBuffer) -> ScrollStitchProgress {
        appendFrame(frame, ignoreBottomOut: false)
    }

    /// Processes a new captured viewport frame and incrementally appends any newly scrolled strip.
    ///
    /// When `ignoreBottomOut` is `true`, identical / stationary frames do not increment
    /// `consecutiveIdenticalFrames` or trigger `.bottomReached` (useful during manual scrolling pauses).
    @discardableResult
    public func appendFrame(_ frame: PixelBuffer, ignoreBottomOut: Bool) -> ScrollStitchProgress {
        guard !frame.isEmpty else {
            return currentProgress()
        }
        guard shouldStopReason == nil else {
            return currentProgress()
        }

        // First frame initializes session geometry and seeds strip 0.
        if frameCount == 0 {
            let normalized = normalizeTightStride(frame)
            frameWidth = normalized.width
            frameHeight = normalized.height
            frameFormat = normalized.format
            tightRowBytes = frameWidth * frameFormat.bytesPerPixel
            frameCount = 1

            let initialStrip = StitchedStrip(pixels: normalized, sourceFrameIndex: 0, globalYOffset: 0)
            strips.append(initialStrip)
            stitchedBodyHeight = frameHeight
            stripBytesTotal = initialStrip.byteCount
            committedActiveBottom = frameHeight

            lastFrame = normalized
            lastFrameLuma = normalized.toLuma8()
            lastDeltaY = 0
            lastConfidence = 1.0
            lowConfidenceWarning = false
            consecutiveIdenticalFrames = 0

            evaluateInitialFrameGuardrails()
            return currentProgress()
        }

        // Ignore dimension or pixel format mismatches without crashing or corrupting accumulated strips.
        guard frame.width == frameWidth,
              frame.height == frameHeight,
              frame.format == frameFormat,
              let previousFrame = lastFrame,
              let previousLuma = lastFrameLuma else {
            return currentProgress()
        }

        let currentFrameIndex = frameCount
        let currLuma = frame.toLuma8()

        // Step 1: Detect sticky bands and check frame identity.
        let candidateBands: StickyBands
        let detectorSawIdentical: Bool
        if config.excludeStickyHeadersAndFooters {
            let analysis = stickyDetector.analyze(previous: previousLuma, current: currLuma)
            detectorSawIdentical = analysis.isIdenticalFrame
            if analysis.isIdenticalFrame {
                candidateBands = detectedStickyBands
            } else if hasLockedStickyBands {
                // True sticky bands remain stationary across all scrolling frames, so take the intersection.
                candidateBands = StickyBands(
                    topHeight: min(lockedStickyTop, analysis.bands.topHeight),
                    bottomHeight: min(lockedStickyBottom, analysis.bands.bottomHeight),
                    rightScrollbarWidth: min(lockedRightScrollbarWidth, analysis.bands.rightScrollbarWidth)
                )
            } else {
                candidateBands = analysis.bands
            }
        } else {
            detectorSawIdentical = false
            candidateBands = .zero
        }

        // Step 2: Handle identical frame / bottom-out detection before alignment if already detected.
        if detectorSawIdentical {
            return recordIdenticalFrame(ignoreBottomOut: ignoreBottomOut)
        }

        // Step 3: Estimate vertical displacement inside the active content region.
        let alignment = aligner.align(
            previous: previousLuma,
            current: currLuma,
            stickyBands: candidateBands
        )

        if alignment.isIdenticalFrame {
            return recordIdenticalFrame(ignoreBottomOut: ignoreBottomOut)
        }

        frameCount += 1

        // Step 4: Low-confidence guard — refuse unsafe blind stitching on ambiguous or unmatched frames.
        guard alignment.deltaY > 0 && alignment.confidence >= aligner.minConfidence else {
            lastDeltaY = 0
            lastConfidence = alignment.confidence
            lowConfidenceWarning = true
            checkFrameCountGuardrail()
            return currentProgress()
        }

        // Step 5: High-confidence scroll detected — refine sticky bands and enforce height/memory guardrails.
        consecutiveIdenticalFrames = 0
        lowConfidenceWarning = false
        lastConfidence = alignment.confidence

        let effectiveStickyTop = config.excludeStickyHeadersAndFooters ? candidateBands.topHeight : 0
        let effectiveStickyBottom = config.excludeStickyHeadersAndFooters ? candidateBands.bottomHeight : 0
        let effectiveScrollbar = config.excludeStickyHeadersAndFooters ? candidateBands.rightScrollbarWidth : 0
        let newActiveBottom = frameHeight - effectiveStickyBottom
        let deltaY = alignment.deltaY

        let currentTotalHeight = stitchedBodyHeight + trailingFooterHeight
        let maxHeight = max(1, config.maxHeightPixels)
        let maxMemory = max(tightRowBytes, config.maxMemoryBytes)
        let workingBytes = retainedWorkingBytes

        let initialTrimRows = (strips.count == 1 && newActiveBottom < committedActiveBottom)
            ? (committedActiveBottom - newActiveBottom)
            : 0
        let backfillRows = (newActiveBottom > committedActiveBottom)
            ? (newActiveBottom - committedActiveBottom)
            : 0

        if backfillRows > 0 {
            let availableBeforeBackfill = max(0, maxMemory - (stripBytesTotal + workingBytes))
            let availableBackfillRows = tightRowBytes > 0 ? (availableBeforeBackfill / tightRowBytes) : 0
            if availableBackfillRows < backfillRows {
                lastDeltaY = 0
                shouldStopReason = .maxMemoryReached
                return currentProgress()
            }
        }

        let projectedBaseStripBytes = stripBytesTotal
            - (initialTrimRows * tightRowBytes)
            + (backfillRows * tightRowBytes)
        let projectedBaseBytes = projectedBaseStripBytes + workingBytes

        let remainingHeightRows = max(0, maxHeight - currentTotalHeight)
        let remainingMemoryBytes = max(0, maxMemory - projectedBaseBytes)
        let remainingMemoryRows = tightRowBytes > 0 ? (remainingMemoryBytes / tightRowBytes) : 0

        let projectedHeight = currentTotalHeight + deltaY
        let projectedBytes = projectedBaseBytes + (deltaY * tightRowBytes)
        let hitsHeightLimit = projectedHeight >= maxHeight
        let hitsMemoryLimit = projectedBytes >= maxMemory

        let allowedNewRows = min(deltaY, min(remainingHeightRows, remainingMemoryRows))

        var guardrailStop: ScrollStitchStopReason?
        if hitsHeightLimit && (!hitsMemoryLimit || remainingHeightRows <= remainingMemoryRows) {
            guardrailStop = .maxHeightReached
        } else if hitsMemoryLimit {
            guardrailStop = .maxMemoryReached
        }

        guard allowedNewRows > 0 else {
            lastDeltaY = 0
            shouldStopReason = guardrailStop ?? (frameCount >= config.maxFrames ? .maxFramesReached : nil)
            return currentProgress()
        }

        // Commit refined sticky bands now that we are accepting this scroll step.
        lockedStickyTop = effectiveStickyTop
        lockedStickyBottom = effectiveStickyBottom
        lockedRightScrollbarWidth = effectiveScrollbar
        hasLockedStickyBands = true

        // On the very first scrolling transition, trim the initial frame's sticky footer once (O(1)).
        if strips.count == 1 && newActiveBottom < committedActiveBottom {
            let trimmedInitial = strips[0].pixels.cropped(
                x: 0,
                y: 0,
                width: frameWidth,
                height: newActiveBottom
            )
            strips[0] = StitchedStrip(pixels: trimmedInitial, sourceFrameIndex: 0, globalYOffset: 0)
            stitchedBodyHeight = trimmedInitial.height
            stripBytesTotal = trimmedInitial.byteCount
            committedActiveBottom = newActiveBottom
        } else if newActiveBottom > committedActiveBottom {
            // Sticky bottom shrunk (e.g. an earlier frame pair had blank padding above the real footer).
            // Backfill the newly revealed active rows from `previousFrame` to maintain pixel-exact continuity.
            let backfillHeight = newActiveBottom - committedActiveBottom
            let backfillSlice = previousFrame.cropped(
                x: 0,
                y: committedActiveBottom,
                width: frameWidth,
                height: backfillHeight
            )
            let backfillStrip = StitchedStrip(
                pixels: backfillSlice,
                sourceFrameIndex: max(0, currentFrameIndex - 1),
                globalYOffset: stitchedBodyHeight
            )
            strips.append(backfillStrip)
            stitchedBodyHeight += backfillStrip.height
            stripBytesTotal += backfillStrip.byteCount
            committedActiveBottom = newActiveBottom
        }

        // Append only the newly scrolled active strip `[newActiveBottom - deltaY ..< newActiveBottom - deltaY + allowedNewRows]`.
        let sliceStartY = max(0, newActiveBottom - deltaY)
        let clampedSliceHeight = min(allowedNewRows, max(0, newActiveBottom - sliceStartY))
        if clampedSliceHeight > 0 {
            let newSlice = frame.cropped(
                x: 0,
                y: sliceStartY,
                width: frameWidth,
                height: clampedSliceHeight
            )
            let newStrip = StitchedStrip(
                pixels: newSlice,
                sourceFrameIndex: currentFrameIndex,
                globalYOffset: stitchedBodyHeight
            )
            strips.append(newStrip)
            stitchedBodyHeight += newStrip.height
            stripBytesTotal += newStrip.byteCount
        }

        lastDeltaY = clampedSliceHeight
        lastFrame = normalizeTightStride(frame)
        lastFrameLuma = currLuma

        if let stop = guardrailStop {
            shouldStopReason = stop
        } else {
            checkFrameCountGuardrail()
        }

        return currentProgress()
    }

    /// Allocates the final stitched canvas once, combining all accumulated strips and the trailing
    /// sticky footer (if any), with optional post-capture top and bottom trimming.
    public func composeFinalImage(trimTopPixels: Int = 0, trimBottomPixels: Int = 0) -> PixelBuffer? {
        guard !strips.isEmpty, frameWidth > 0 else {
            return nil
        }

        let chunks = buildRenderChunks()
        let rawHeight = stitchedBodyHeight + trailingFooterHeight
        guard rawHeight > 0 else {
            return nil
        }

        let safeTrimTop = max(0, trimTopPixels)
        let safeTrimBottom = max(0, trimBottomPixels)
        let startY = min(rawHeight, safeTrimTop)
        let endY = max(startY, rawHeight - safeTrimBottom)
        let finalHeight = endY - startY
        guard finalHeight > 0 else {
            return nil
        }

        let dstStride = tightRowBytes
        let totalBytes = dstStride * finalHeight
        let out = [UInt8](unsafeUninitializedCapacity: totalBytes) { dstBuf, initializedCount in
            guard let dstBase = dstBuf.baseAddress else { return }
            let dstRawBase = UnsafeMutableRawPointer(dstBase)
            for chunk in chunks {
                let copyStart = max(chunk.globalStartY, startY)
                let copyEnd = min(chunk.globalEndY, endY)
                guard copyEnd > copyStart else { continue }

                let rowCount = copyEnd - copyStart
                let srcRowStart = chunk.srcYOffset + (copyStart - chunk.globalStartY)
                let dstRowStart = copyStart - startY
                let srcStride = chunk.buffer.bytesPerRow

                chunk.buffer.bytes.withUnsafeBytes { srcRaw in
                    guard let srcBase = srcRaw.baseAddress else { return }
                    if srcStride == dstStride {
                        let srcPtr = srcBase.advanced(by: srcRowStart * srcStride)
                        let dstPtr = dstRawBase.advanced(by: dstRowStart * dstStride)
                        memcpy(dstPtr, srcPtr, rowCount * dstStride)
                    } else {
                        for row in 0..<rowCount {
                            let srcPtr = srcBase.advanced(by: (srcRowStart + row) * srcStride)
                            let dstPtr = dstRawBase.advanced(by: (dstRowStart + row) * dstStride)
                            memcpy(dstPtr, srcPtr, dstStride)
                        }
                    }
                }
            }
            initializedCount = totalBytes
        }

        return PixelBuffer(
            width: frameWidth,
            height: finalHeight,
            format: frameFormat,
            bytesPerRow: dstStride,
            bytes: out
        )
    }

    /// Generates an aspect-preserving live preview thumbnail directly from append-only strips
    /// without allocating a full-resolution stitched canvas.
    ///
    /// When `maxTailHeight` is specified, only the trailing `maxTailHeight` physical rows are
    /// sampled in O(1) time and memory relative to total stitched height.
    public func buildPreviewThumbnail(maxWidth: Int = 200, maxTailHeight: Int? = nil) -> PixelBuffer? {
        guard !strips.isEmpty, frameWidth > 0, maxWidth > 0 else {
            return nil
        }

        let rawHeight = stitchedBodyHeight + trailingFooterHeight
        guard rawHeight > 0 else {
            return nil
        }

        let sampleHeight: Int
        let windowStartY: Int
        if let tailLimit = maxTailHeight {
            guard tailLimit > 0 else { return nil }
            sampleHeight = min(rawHeight, tailLimit)
            windowStartY = rawHeight - sampleHeight
        } else {
            sampleHeight = rawHeight
            windowStartY = 0
        }

        let chunks = windowStartY > 0
            ? buildTailRenderChunks(windowStartY: windowStartY, rawHeight: rawHeight)
            : buildRenderChunks()
        guard !chunks.isEmpty else {
            return nil
        }

        let targetW = min(frameWidth, maxWidth)
        let targetH = max(1, Int((Double(sampleHeight) * Double(targetW) / Double(frameWidth)).rounded()))
        let bpp = frameFormat.bytesPerPixel
        let dstStride = targetW * bpp
        let totalBytes = dstStride * targetH

        let scaleX = Double(frameWidth) / Double(targetW)
        let scaleY = Double(sampleHeight) / Double(targetH)

        // Precompute horizontal source offsets once for fast row sampling.
        var srcXOffsets = [Int](repeating: 0, count: targetW)
        for dx in 0..<targetW {
            let sx = min(frameWidth - 1, Int((Double(dx) + 0.5) * scaleX))
            srcXOffsets[dx] = sx * bpp
        }

        let out = [UInt8](unsafeUninitializedCapacity: totalBytes) { dstBuf, initializedCount in
            guard let dstBase = dstBuf.baseAddress else { return }
            srcXOffsets.withUnsafeBufferPointer { xOffBuf in
                guard let xOffPtr = xOffBuf.baseAddress else { return }
                var chunkIndex = 0
                for dy in 0..<targetH {
                    let sy = windowStartY + min(sampleHeight - 1, Int((Double(dy) + 0.5) * scaleY))
                    while chunkIndex + 1 < chunks.count && sy >= chunks[chunkIndex].globalEndY {
                        chunkIndex += 1
                    }

                    let chunk = chunks[chunkIndex]
                    let localY = chunk.srcYOffset + (sy - chunk.globalStartY)
                    let srcRowOff = localY * chunk.buffer.bytesPerRow
                    let dstRowPtr = dstBase.advanced(by: dy * dstStride)

                    chunk.buffer.bytes.withUnsafeBufferPointer { srcBuf in
                        guard let srcBase = srcBuf.baseAddress else { return }
                        let srcRowPtr = srcBase.advanced(by: srcRowOff)
                        if bpp == 4 {
                            var dx = 0
                            var dOff = 0
                            while dx < targetW {
                                let sOff = xOffPtr[dx]
                                dstRowPtr[dOff] = srcRowPtr[sOff]
                                dstRowPtr[dOff + 1] = srcRowPtr[sOff + 1]
                                dstRowPtr[dOff + 2] = srcRowPtr[sOff + 2]
                                dstRowPtr[dOff + 3] = srcRowPtr[sOff + 3]
                                dx += 1
                                dOff += 4
                            }
                        } else {
                            for dx in 0..<targetW {
                                let sOff = xOffPtr[dx]
                                let dOff = dx * bpp
                                for c in 0..<bpp {
                                    dstRowPtr[dOff + c] = srcRowPtr[sOff + c]
                                }
                            }
                        }
                    }
                }
            }
            initializedCount = totalBytes
        }

        return PixelBuffer(
            width: targetW,
            height: targetH,
            format: frameFormat,
            bytesPerRow: dstStride,
            bytes: out
        )
    }

    // MARK: - Private Helpers

    private struct RenderChunk {
        let buffer: PixelBuffer
        let srcYOffset: Int
        let globalStartY: Int
        let globalEndY: Int
    }

    private var trailingFooterHeight: Int {
        guard lastFrame != nil, frameHeight > committedActiveBottom else { return 0 }
        return frameHeight - committedActiveBottom
    }

    private var retainedWorkingBytes: Int {
        (lastFrame?.byteCount ?? 0) + (lastFrameLuma?.byteCount ?? 0)
    }

    private var retainedTotalBytes: Int {
        stripBytesTotal + retainedWorkingBytes
    }

    private func buildRenderChunks() -> [RenderChunk] {
        var chunks: [RenderChunk] = []
        chunks.reserveCapacity(strips.count + 1)

        var cursorY = 0
        for strip in strips {
            let h = strip.height
            guard h > 0 else { continue }
            chunks.append(
                RenderChunk(
                    buffer: strip.pixels,
                    srcYOffset: 0,
                    globalStartY: cursorY,
                    globalEndY: cursorY + h
                )
            )
            cursorY += h
        }

        let footerH = trailingFooterHeight
        if footerH > 0, let tailFrame = lastFrame {
            chunks.append(
                RenderChunk(
                    buffer: tailFrame,
                    srcYOffset: committedActiveBottom,
                    globalStartY: cursorY,
                    globalEndY: cursorY + footerH
                )
            )
        }

        return chunks
    }

    private func buildTailRenderChunks(windowStartY: Int, rawHeight: Int) -> [RenderChunk] {
        var reversedChunks: [RenderChunk] = []
        var cursorEndY = rawHeight

        let footerH = trailingFooterHeight
        if footerH > 0, let tailFrame = lastFrame {
            let startY = cursorEndY - footerH
            reversedChunks.append(
                RenderChunk(
                    buffer: tailFrame,
                    srcYOffset: committedActiveBottom,
                    globalStartY: startY,
                    globalEndY: cursorEndY
                )
            )
            cursorEndY = startY
        }

        var idx = strips.count - 1
        while idx >= 0 && cursorEndY > windowStartY {
            let strip = strips[idx]
            let h = strip.height
            if h > 0 {
                let startY = cursorEndY - h
                reversedChunks.append(
                    RenderChunk(
                        buffer: strip.pixels,
                        srcYOffset: 0,
                        globalStartY: startY,
                        globalEndY: cursorEndY
                    )
                )
                cursorEndY = startY
            }
            idx -= 1
        }

        reversedChunks.reverse()
        return reversedChunks
    }

    private func normalizeTightStride(_ frame: PixelBuffer) -> PixelBuffer {
        let tight = frame.width * frame.format.bytesPerPixel
        if frame.bytesPerRow == tight && frame.bytes.count == tight * frame.height {
            return frame
        }
        return frame.cropped(x: 0, y: 0, width: frame.width, height: frame.height)
    }

    private func recordIdenticalFrame(ignoreBottomOut: Bool) -> ScrollStitchProgress {
        lastDeltaY = 0
        lastConfidence = 1.0
        lowConfidenceWarning = false

        if ignoreBottomOut {
            return currentProgress()
        }

        frameCount += 1
        consecutiveIdenticalFrames += 1

        if consecutiveIdenticalFrames >= max(1, config.bottomOutConsecutiveFrames) {
            shouldStopReason = .bottomReached
        } else {
            checkFrameCountGuardrail()
        }
        return currentProgress()
    }

    private func evaluateInitialFrameGuardrails() {
        let maxHeight = max(1, config.maxHeightPixels)
        let maxMemory = max(tightRowBytes, config.maxMemoryBytes)
        if stitchedBodyHeight >= maxHeight {
            shouldStopReason = .maxHeightReached
        } else if retainedTotalBytes >= maxMemory {
            shouldStopReason = .maxMemoryReached
        } else {
            checkFrameCountGuardrail()
        }
    }

    private func checkFrameCountGuardrail() {
        if shouldStopReason == nil && frameCount >= max(1, config.maxFrames) {
            shouldStopReason = .maxFramesReached
        }
    }
}
