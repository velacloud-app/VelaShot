import Foundation

/// Describes one horizontal strip ("tile band") of an image for adaptive tiled OCR.
public struct OCRTileBand: Equatable, Hashable, Sendable {
    public let index: Int
    public let yStart: Int
    public let height: Int
    public let overlapTop: Int
    public let overlapBottom: Int

    public init(
        index: Int,
        yStart: Int,
        height: Int,
        overlapTop: Int,
        overlapBottom: Int
    ) {
        self.index = index
        self.yStart = yStart
        self.height = height
        self.overlapTop = overlapTop
        self.overlapBottom = overlapBottom
    }

    /// Exclusive ending Y coordinate (`yStart + height`) in top-left image pixels.
    public var yEnd: Int {
        yStart + height
    }
}

/// One recognized text line fragment located in global top-left pixel coordinates (`0...imageHeight`).
public struct OCRLineFragment: Equatable, Hashable, Sendable {
    public let text: String
    public let tileIndex: Int
    public let globalMinY: Double
    public let globalMaxY: Double
    public let globalMinX: Double
    public let globalMaxX: Double

    public init(
        text: String,
        tileIndex: Int,
        globalMinY: Double,
        globalMaxY: Double,
        globalMinX: Double,
        globalMaxX: Double
    ) {
        self.text = text
        self.tileIndex = tileIndex
        self.globalMinY = globalMinY
        self.globalMaxY = globalMaxY
        self.globalMinX = globalMinX
        self.globalMaxX = globalMaxX
    }

    /// Vertical midpoint of the fragment in global top-left image pixels.
    public var midY: Double {
        (globalMinY + globalMaxY) * 0.5
    }
}

/// Pure-Foundation adaptive tile band planner and seam-overlap deduplicator for Vision OCR
/// on both standard screenshots and ultra-tall scrolling captures.
public enum OCRTilePlanner {
    /// Horizontal bounding-box tolerance (in pixels) when deciding whether two adjacent-tile
    /// fragments at the same seam Y overlap horizontally (prevents merging separate table columns).
    private static let horizontalOverlapTolerancePx: Double = 16.0

    /// Maximum height-to-width aspect ratio allowed for a single untiled OCR pass before splitting
    /// so narrow tall strips retain crisp neural text detector resolution.
    private static let maxSinglePassAspectRatio: Double = 4.0

    /// Plans horizontal OCR tile bands covering `0 ..< imageHeight`.
    ///
    /// - Normal screenshots (`imageHeight <= maxBandHeight` and aspect ratio `<= 4.0`) produce
    ///   a single band covering the full image with zero tiling overhead.
    /// - Tall scrolling captures (including `> 16,384 px` where single-pass Vision silently drops
    ///   output) or extreme-aspect strips are partitioned into overlapping bands of height
    ///   `<= maxBandHeight` with exact `overlapPixels` overlap between consecutive bands.
    public static func planBands(
        imageWidth: Int,
        imageHeight: Int,
        maxBandHeight: Int = 4000,
        overlapPixels: Int = 120
    ) -> [OCRTileBand] {
        guard imageHeight > 0 else { return [] }

        let safeMaxBandHeight = max(2, maxBandHeight)
        let isExtremeAspect = imageWidth > 0
            && (Double(imageHeight) / Double(imageWidth) > maxSinglePassAspectRatio)

        if imageHeight <= safeMaxBandHeight && !isExtremeAspect {
            return [
                OCRTileBand(
                    index: 0,
                    yStart: 0,
                    height: imageHeight,
                    overlapTop: 0,
                    overlapBottom: 0
                )
            ]
        }

        // For narrow extreme-aspect strips, cap each band so its aspect stays reasonable while
        // still never exceeding `safeMaxBandHeight` or creating pathologically tiny strips.
        let effectiveMaxBandHeight: Int
        if isExtremeAspect {
            let minPracticalBand = min(safeMaxBandHeight, 256)
            let aspectCapped = max(minPracticalBand, Int((Double(imageWidth) * maxSinglePassAspectRatio).rounded(.down)))
            effectiveMaxBandHeight = min(safeMaxBandHeight, aspectCapped)
        } else {
            effectiveMaxBandHeight = safeMaxBandHeight
        }

        if imageHeight <= effectiveMaxBandHeight {
            return [
                OCRTileBand(
                    index: 0,
                    yStart: 0,
                    height: imageHeight,
                    overlapTop: 0,
                    overlapBottom: 0
                )
            ]
        }

        let safeOverlap = max(0, min(overlapPixels, effectiveMaxBandHeight / 2))
        let stride = max(1, effectiveMaxBandHeight - safeOverlap)

        var rawRanges: [(yStart: Int, height: Int)] = []
        var yStart = 0
        while yStart < imageHeight {
            let remaining = imageHeight - yStart
            let bandHeight = min(effectiveMaxBandHeight, remaining)
            rawRanges.append((yStart: yStart, height: bandHeight))

            let bandEnd = yStart + bandHeight
            if bandEnd >= imageHeight {
                break
            }
            let nextStart = yStart + stride
            // Safety guard against degenerate parameters.
            yStart = max(yStart + 1, nextStart)
        }

        var bands: [OCRTileBand] = []
        bands.reserveCapacity(rawRanges.count)
        for idx in 0..<rawRanges.count {
            let current = rawRanges[idx]
            let currentEnd = current.yStart + current.height

            let overlapTop: Int
            if idx == 0 {
                overlapTop = 0
            } else {
                let prevEnd = rawRanges[idx - 1].yStart + rawRanges[idx - 1].height
                overlapTop = max(0, prevEnd - current.yStart)
            }

            let overlapBottom: Int
            if idx == rawRanges.count - 1 {
                overlapBottom = 0
            } else {
                let nextStart = rawRanges[idx + 1].yStart
                overlapBottom = max(0, currentEnd - nextStart)
            }

            bands.append(
                OCRTileBand(
                    index: idx,
                    yStart: current.yStart,
                    height: current.height,
                    overlapTop: overlapTop,
                    overlapBottom: overlapBottom
                )
            )
        }

        return bands
    }

    /// Merges fragments across all OCR tiles into top-to-bottom, left-to-right reading order while
    /// deduplicating overlapping or seam-clipped lines from adjacent tiles (`abs(a.tileIndex - b.tileIndex) == 1`).
    ///
    /// Legitimate repeated lines located far apart in the document (or in distinct horizontal columns)
    /// are strictly preserved.
    public static func mergeAndDeduplicate(
        _ fragments: [OCRLineFragment],
        yOverlapTolerancePx: Double = 18.0
    ) -> [String] {
        guard !fragments.isEmpty else { return [] }

        let safeTolerance = max(0.0, yOverlapTolerancePx)

        var entries: [NormalizedEntry] = []
        entries.reserveCapacity(fragments.count)
        for fragment in fragments {
            let trimmed = fragment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let normalized = normalizeForComparison(trimmed)
            guard !normalized.isEmpty else { continue }
            entries.append(
                NormalizedEntry(
                    trimmedText: trimmed,
                    normalizedText: normalized,
                    fragment: fragment,
                    midY: fragment.midY
                )
            )
        }

        guard !entries.isEmpty else { return [] }

        // 1. Sort strictly by vertical midpoint for linear-window seam deduplication.
        entries.sort { lhs, rhs in
            if lhs.midY != rhs.midY { return lhs.midY < rhs.midY }
            if lhs.fragment.globalMinY != rhs.fragment.globalMinY {
                return lhs.fragment.globalMinY < rhs.fragment.globalMinY
            }
            if lhs.fragment.globalMinX != rhs.fragment.globalMinX {
                return lhs.fragment.globalMinX < rhs.fragment.globalMinX
            }
            if lhs.fragment.tileIndex != rhs.fragment.tileIndex {
                return lhs.fragment.tileIndex < rhs.fragment.tileIndex
            }
            return lhs.trimmedText.count > rhs.trimmedText.count
        }

        // 2. Deduplicate adjacent-tile overlap seam fragments, preferring longer/more complete lines.
        var kept: [NormalizedEntry] = []
        kept.reserveCapacity(entries.count)

        for candidate in entries {
            var candidateDropped = false
            var supersededIndices: [Int] = []

            // Scan backwards while entries could possibly fall within the seam tolerance window.
            var idx = kept.count - 1
            seamScan: while idx >= 0 {
                let existing = kept[idx]
                if candidate.midY - existing.midY > safeTolerance {
                    break seamScan
                }

                if let outcome = compareSeamOverlap(
                    candidate: candidate,
                    existing: existing,
                    yTolerance: safeTolerance
                ) {
                    switch outcome {
                    case .keepExisting:
                        candidateDropped = true
                        break seamScan
                    case .keepCandidate:
                        supersededIndices.append(idx)
                    }
                }
                idx -= 1
            }

            if candidateDropped {
                continue
            }

            if !supersededIndices.isEmpty {
                // Remove superseded indices from highest to lowest to keep earlier indices valid.
                for removeIdx in supersededIndices {
                    kept.remove(at: removeIdx)
                }
            }

            // Insert candidate maintaining `midY` ascending invariant for subsequent backward scans.
            var insertAt = kept.count
            while insertAt > 0 && kept[insertAt - 1].midY > candidate.midY {
                insertAt -= 1
            }
            kept.insert(candidate, at: insertAt)
        }

        // 3. Sort strictly by `globalMinY` ascending (a valid strict weak ordering).
        kept.sort { lhs, rhs in
            if lhs.fragment.globalMinY != rhs.fragment.globalMinY {
                return lhs.fragment.globalMinY < rhs.fragment.globalMinY
            }
            if lhs.fragment.globalMinX != rhs.fragment.globalMinX {
                return lhs.fragment.globalMinX < rhs.fragment.globalMinX
            }
            if lhs.fragment.tileIndex != rhs.fragment.tileIndex {
                return lhs.fragment.tileIndex < rhs.fragment.tileIndex
            }
            return lhs.trimmedText < rhs.trimmedText
        }

        // 4. Bucket consecutive fragments within `yOverlapTolerancePx` into visual rows, then
        //    sort each row left-to-right by `globalMinX` ascending.
        var orderedLines: [String] = []
        orderedLines.reserveCapacity(kept.count)

        var rowStart = 0
        while rowStart < kept.count {
            let anchorMinY = kept[rowStart].fragment.globalMinY
            var rowEnd = rowStart + 1
            while rowEnd < kept.count && (kept[rowEnd].fragment.globalMinY - anchorMinY) <= safeTolerance {
                rowEnd += 1
            }

            if rowEnd - rowStart == 1 {
                orderedLines.append(kept[rowStart].trimmedText)
            } else {
                var row = Array(kept[rowStart..<rowEnd])
                row.sort { lhs, rhs in
                    if lhs.fragment.globalMinX != rhs.fragment.globalMinX {
                        return lhs.fragment.globalMinX < rhs.fragment.globalMinX
                    }
                    if lhs.fragment.globalMinY != rhs.fragment.globalMinY {
                        return lhs.fragment.globalMinY < rhs.fragment.globalMinY
                    }
                    return lhs.fragment.tileIndex < rhs.fragment.tileIndex
                }
                for entry in row {
                    orderedLines.append(entry.trimmedText)
                }
            }

            rowStart = rowEnd
        }

        return orderedLines
    }

    // MARK: - Private Helpers

    private struct NormalizedEntry {
        let trimmedText: String
        let normalizedText: String
        let fragment: OCRLineFragment
        let midY: Double
    }

    private enum SeamResolution {
        case keepExisting
        case keepCandidate
    }

    private static func compareSeamOverlap(
        candidate: NormalizedEntry,
        existing: NormalizedEntry,
        yTolerance: Double
    ) -> SeamResolution? {
        // Only deduplicate across immediately adjacent tiles.
        guard abs(candidate.fragment.tileIndex - existing.fragment.tileIndex) == 1 else {
            return nil
        }

        // Must lie on the same seam line vertically.
        guard abs(candidate.midY - existing.midY) <= yTolerance else {
            return nil
        }

        // Require horizontal overlap (with tolerance) so independent columns on the same row
        // cannot be merged even if one column's short text is a substring of another column.
        guard horizontallyCompatible(candidate.fragment, existing.fragment) else {
            return nil
        }

        let candNorm = candidate.normalizedText
        let existNorm = existing.normalizedText

        if candNorm == existNorm {
            if candidate.trimmedText.count > existing.trimmedText.count {
                return .keepCandidate
            }
            return .keepExisting
        }

        if candNorm.count > existNorm.count && candNorm.contains(existNorm) {
            return .keepCandidate
        }

        if existNorm.count > candNorm.count && existNorm.contains(candNorm) {
            return .keepExisting
        }

        return nil
    }

    private static func horizontallyCompatible(_ a: OCRLineFragment, _ b: OCRLineFragment) -> Bool {
        let aMin = min(a.globalMinX, a.globalMaxX)
        let aMax = max(a.globalMinX, a.globalMaxX)
        let bMin = min(b.globalMinX, b.globalMaxX)
        let bMax = max(b.globalMinX, b.globalMaxX)
        let overlap = min(aMax, bMax) - max(aMin, bMin)
        return overlap >= -horizontalOverlapTolerancePx
    }

    private static func normalizeForComparison(_ text: String) -> String {
        let canonical = text.precomposedStringWithCanonicalMapping
        let components = canonical.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        return components.joined(separator: " ")
    }
}
