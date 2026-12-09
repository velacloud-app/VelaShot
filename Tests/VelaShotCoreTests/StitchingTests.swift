import XCTest
import VelaShotCore

final class StitchingTests: XCTestCase {

    // MARK: - Synthetic RGBA8 Image Builders

    private struct SyntheticCanvas {
        let width: Int
        let height: Int
        var bytes: [UInt8]

        init(width: Int, height: Int, fill: RGBA8Color = RGBA8Color(hex: 0xFFFFFF)) {
            self.width = width
            self.height = height
            var data = [UInt8](repeating: 0, count: width * height * 4)
            var i = 0
            while i < data.count {
                data[i] = fill.r
                data[i + 1] = fill.g
                data[i + 2] = fill.b
                data[i + 3] = fill.a
                i += 4
            }
            self.bytes = data
        }

        mutating func fillRect(x: Int, y: Int, w: Int, h: Int, color: RGBA8Color) {
            let x0 = max(0, x)
            let y0 = max(0, y)
            let x1 = min(width, x + w)
            let y1 = min(height, y + h)
            guard x1 > x0, y1 > y0 else { return }
            for row in y0..<y1 {
                let rowOff = row * width * 4
                for col in x0..<x1 {
                    let o = rowOff + col * 4
                    bytes[o] = color.r
                    bytes[o + 1] = color.g
                    bytes[o + 2] = color.b
                    bytes[o + 3] = color.a
                }
            }
        }

        mutating func strokeRect(x: Int, y: Int, w: Int, h: Int, color: RGBA8Color, thickness: Int = 1) {
            fillRect(x: x, y: y, w: w, h: thickness, color: color)
            fillRect(x: x, y: y + h - thickness, w: w, h: thickness, color: color)
            fillRect(x: x, y: y, w: thickness, h: h, color: color)
            fillRect(x: x + w - thickness, y: y, w: thickness, h: h, color: color)
        }

        mutating func blit(from source: PixelBuffer, srcY: Int, dstY: Int, height copyH: Int) {
            let clampedH = min(copyH, min(source.height - srcY, height - dstY))
            let copyW = min(source.width, width)
            guard clampedH > 0, copyW > 0, srcY >= 0, dstY >= 0 else { return }
            for r in 0..<clampedH {
                let srcRow = (srcY + r) * source.bytesPerRow
                let dstRow = (dstY + r) * width * 4
                for x in 0..<copyW {
                    let sOff = srcRow + x * 4
                    let dOff = dstRow + x * 4
                    bytes[dOff] = source.bytes[sOff]
                    bytes[dOff + 1] = source.bytes[sOff + 1]
                    bytes[dOff + 2] = source.bytes[sOff + 2]
                    bytes[dOff + 3] = source.bytes[sOff + 3]
                }
            }
        }

        func toPixelBuffer() -> PixelBuffer {
            PixelBuffer(width: width, height: height, format: .rgba8, bytes: bytes)
        }
    }

    private func deterministicHash(_ n: Int) -> UInt64 {
        var x = UInt64(bitPattern: Int64(n &* 0x9E3779B1))
        x ^= x >> 33
        x &*= 0xFF51AFD7ED558CCD
        x ^= x >> 33
        x &*= 0xC4CEB9FE1A85EC53
        x ^= x >> 33
        return x
    }

    /// Generates a rich multi-section scrolling document with unique per-row textures, headers, cards, and text bars.
    private func makeRichDocument(width: Int, height: Int, seedOffset: Int = 0) -> PixelBuffer {
        var canvas = SyntheticCanvas(width: width, height: height, fill: RGBA8Color(hex: 0xF8FAFC))
        let palette: [RGBA8Color] = [
            RGBA8Color(hex: 0x123747),
            RGBA8Color(hex: 0x26B8AB),
            RGBA8Color(hex: 0x2563EB),
            RGBA8Color(hex: 0xD97706),
            RGBA8Color(hex: 0x7C3AED),
            RGBA8Color(hex: 0xDC2626),
            RGBA8Color(hex: 0x059669)
        ]

        // Draw varied section cards plus a deterministic per-row right graphic bar so every row
        // and content column carries distinct, non-repeating luminance texture.
        let cardBackgrounds: [RGBA8Color] = [
            RGBA8Color(hex: 0xF8FAFC),
            RGBA8Color(hex: 0xE6EEF6),
            RGBA8Color(hex: 0xF1F5EE),
            RGBA8Color(hex: 0xE2E8F0),
            RGBA8Color(hex: 0xFAF3E8)
        ]

        var y = 0
        var blockIdx = 0
        while y < height {
            let h = Int(deterministicHash(blockIdx + seedOffset * 101) % 30) + 46
            let cardBg = cardBackgrounds[(blockIdx + seedOffset) % cardBackgrounds.count]
            canvas.fillRect(x: 0, y: y, w: width, h: min(h, height - y), color: cardBg)

            // Colored left accent stripe and top heading bar.
            let accent = palette[(blockIdx + seedOffset) % palette.count]
            canvas.fillRect(x: 8, y: y + 4, w: 6, h: max(4, min(h - 8, height - y - 4)), color: accent)

            let headingW = 60 + Int(deterministicHash(blockIdx * 13 + seedOffset) % UInt64(max(20, width - 110)))
            canvas.fillRect(x: 22, y: y + 6, w: headingW, h: 10, color: accent)

            // Simulated text lines with pseudo-random word segments across the width.
            var textY = y + 22
            var lineIdx = 0
            while textY + 6 < y + h - 4 && textY + 6 < height {
                var x = 22
                var wordIdx = 0
                while x + 16 < width - 74 {
                    let hash = deterministicHash(blockIdx * 997 + lineIdx * 53 + wordIdx * 11 + seedOffset * 37)
                    let wordW = 12 + Int(hash % 36)
                    let shade = UInt8(40 + Int((hash >> 8) % 90))
                    canvas.fillRect(
                        x: x,
                        y: textY,
                        w: min(wordW, width - 74 - x),
                        h: 5,
                        color: RGBA8Color(r: shade, g: shade + 6, b: shade + 12)
                    )
                    x += wordW + 6 + Int((hash >> 16) % 8)
                    wordIdx += 1
                    if wordIdx > 8 { break }
                }
                textY += 10
                lineIdx += 1
            }

            // Bottom subtle divider line.
            if y + h - 1 < height {
                canvas.fillRect(x: 0, y: y + h - 1, w: width, h: 1, color: RGBA8Color(hex: 0xCBD5E1))
            }

            y += h
            blockIdx += 1
        }

        // Per-row sparkline / chart column well inside the active evaluation width so no two distinct rows
        // share identical luma, plus a 2px marker directly left of a 12px scrollbar.
        let chartRight = max(40, width - 48)
        let chartWidth = min(56, max(20, chartRight - 24))
        let chartLeft = chartRight - chartWidth
        let scrollbarBoundaryX = max(0, width - 14)
        for row in 0..<height {
            let h = deterministicHash(row * 73 + seedOffset * 193 + 7)
            let barW = 14 + Int(h % UInt64(max(6, chartWidth - 14)))
            let barX = chartLeft + Int((h >> 12) % UInt64(max(1, chartWidth - barW)))
            let shade = UInt8(36 + Int((h >> 20) % 120))
            canvas.fillRect(
                x: barX,
                y: row,
                w: barW,
                h: 1,
                color: RGBA8Color(r: shade, g: shade + 12, b: shade + 24)
            )
            let edgeShade = UInt8(60 + Int((h >> 28) % 160))
            canvas.fillRect(
                x: scrollbarBoundaryX,
                y: row,
                w: 2,
                h: 1,
                color: RGBA8Color(r: edgeShade, g: edgeShade, b: edgeShade)
            )
        }
        return canvas.toPixelBuffer()
    }

    /// Generates a synthetic webpage viewport with 60px sticky header, 40px sticky footer,
    /// 12px stationary right scrollbar, and a 36x36 floating corner badge.
    private func makeWebPageFrame(
        bodyDocument: PixelBuffer,
        scrollOffsetY: Int,
        viewportHeight: Int = 400,
        stickyTop: Int = 60,
        stickyBottom: Int = 40,
        scrollbarWidth: Int = 12,
        includeFloatingBadge: Bool = true
    ) -> PixelBuffer {
        let width = bodyDocument.width
        let activeHeight = viewportHeight - stickyTop - stickyBottom
        var canvas = SyntheticCanvas(width: width, height: viewportHeight, fill: RGBA8Color(hex: 0xFFFFFF))

        // Active scrollable content
        canvas.blit(from: bodyDocument, srcY: scrollOffsetY, dstY: stickyTop, height: activeHeight)

        // Sticky top header (60px)
        if stickyTop > 0 {
            canvas.fillRect(x: 0, y: 0, w: width, h: stickyTop, color: RGBA8Color(hex: 0x123747))
            canvas.fillRect(x: 16, y: 16, w: 28, h: 28, color: RGBA8Color(hex: 0x26B8AB))
            canvas.fillRect(x: 56, y: 20, w: 96, h: 10, color: RGBA8Color(hex: 0xFFFFFF))
            canvas.fillRect(x: 56, y: 34, w: 62, h: 6, color: RGBA8Color(hex: 0x94A3B8))
            canvas.fillRect(x: width - 92, y: 20, w: 34, h: 16, color: RGBA8Color(hex: 0x1E4E63))
            canvas.fillRect(x: width - 50, y: 20, w: 34, h: 16, color: RGBA8Color(hex: 0x26B8AB))
            canvas.fillRect(x: 0, y: stickyTop - 2, w: width, h: 2, color: RGBA8Color(hex: 0x26B8AB))
        }

        // Sticky bottom footer (40px)
        if stickyBottom > 0 {
            let footerY = viewportHeight - stickyBottom
            canvas.fillRect(x: 0, y: footerY, w: width, h: stickyBottom, color: RGBA8Color(hex: 0x1E293B))
            canvas.fillRect(x: 0, y: footerY, w: width, h: 2, color: RGBA8Color(hex: 0x475569))
            canvas.fillRect(x: 18, y: footerY + 14, w: 72, h: 10, color: RGBA8Color(hex: 0xCBD5E1))
            canvas.fillRect(x: width - 98, y: footerY + 12, w: 80, h: 14, color: RGBA8Color(hex: 0x334155))
        }

        // Stationary 12px right scrollbar across active vertical range
        if scrollbarWidth > 0 {
            let sbX = width - scrollbarWidth
            canvas.fillRect(x: sbX, y: stickyTop, w: scrollbarWidth, h: activeHeight, color: RGBA8Color(hex: 0xE2E8F0))
            canvas.fillRect(x: sbX, y: stickyTop, w: 1, h: activeHeight, color: RGBA8Color(hex: 0xCBD5E1))
            canvas.fillRect(
                x: sbX + 3,
                y: stickyTop + 28,
                w: max(2, scrollbarWidth - 6),
                h: min(72, max(16, activeHeight / 4)),
                color: RGBA8Color(hex: 0x94A3B8)
            )
        }

        // Small stationary floating corner FAB above the footer and left of the scrollbar
        if includeFloatingBadge {
            let fabSize = 36
            let fabX = width - scrollbarWidth - fabSize - 8
            let fabY = viewportHeight - stickyBottom - fabSize - 10
            canvas.fillRect(x: fabX, y: fabY, w: fabSize, h: fabSize, color: RGBA8Color(hex: 0x26B8AB))
            canvas.fillRect(x: fabX + 15, y: fabY + 8, w: 6, h: 20, color: RGBA8Color(hex: 0xFFFFFF))
            canvas.fillRect(x: fabX + 8, y: fabY + 15, w: 20, h: 6, color: RGBA8Color(hex: 0xFFFFFF))
        }

        return canvas.toPixelBuffer()
    }

    /// Generates a synthetic chat log with light-gray background and spaced incoming/outgoing message bubbles.
    private func makeChatLogDocument(width: Int, height: Int, lowContrastOnly: Bool = false) -> PixelBuffer {
        let bgColor = lowContrastOnly ? RGBA8Color(hex: 0xF0F0F0) : RGBA8Color(hex: 0xF2F2F5)
        var canvas = SyntheticCanvas(width: width, height: height, fill: bgColor)

        var y = 18
        var msgIdx = 0
        while y + 48 < height {
            let hHash = deterministicHash(msgIdx * 131 + 17)
            let isOutgoing = (msgIdx % 2 == 1)
            let lineCount = 1 + Int(hHash % 3)
            let bubbleH = 18 + lineCount * 14
            let bubbleW = 105 + Int((hHash >> 8) % UInt64(max(30, width - 175)))

            // Periodic centered timestamp pill in the gap
            if msgIdx % 4 == 0 && msgIdx > 0 {
                let pillW = 68 + Int((hHash >> 12) % 24)
                let pillX = (width - pillW) / 2
                canvas.fillRect(
                    x: pillX,
                    y: y,
                    w: pillW,
                    h: 14,
                    color: lowContrastOnly ? RGBA8Color(hex: 0xE6E6E6) : RGBA8Color(hex: 0xE2E5EC)
                )
                y += 24
                if y + bubbleH >= height { break }
            }

            if isOutgoing {
                let bx = width - 14 - bubbleW
                let fill = lowContrastOnly ? RGBA8Color(hex: 0xFFFFFF) : RGBA8Color(hex: 0xD7F5EE)
                let border = lowContrastOnly ? RGBA8Color(hex: 0xDEDEDE) : RGBA8Color(hex: 0xB8E3D9)
                canvas.fillRect(x: bx, y: y, w: bubbleW, h: bubbleH, color: fill)
                canvas.strokeRect(x: bx, y: y, w: bubbleW, h: bubbleH, color: border, thickness: 1)

                if !lowContrastOnly {
                    for line in 0..<lineCount {
                        let lineW = max(24, bubbleW - 22 - Int(deterministicHash(msgIdx * 29 + line * 7) % 42))
                        canvas.fillRect(
                            x: bx + 10,
                            y: y + 10 + line * 14,
                            w: min(lineW, bubbleW - 20),
                            h: 6,
                            color: RGBA8Color(hex: 0x1E3A46)
                        )
                    }
                }
            } else {
                // Left avatar + white incoming bubble
                let avatarColor = lowContrastOnly
                    ? RGBA8Color(hex: 0xE0E0E0)
                    : (msgIdx % 4 == 0 ? RGBA8Color(hex: 0x26B8AB) : RGBA8Color(hex: 0x3B82F6))
                canvas.fillRect(x: 12, y: y + 2, w: 24, h: 24, color: avatarColor)

                let bx = 44
                let fill = RGBA8Color(hex: 0xFFFFFF)
                let border = lowContrastOnly ? RGBA8Color(hex: 0xDFDFDF) : RGBA8Color(hex: 0xD8DCE2)
                canvas.fillRect(x: bx, y: y, w: bubbleW, h: bubbleH, color: fill)
                canvas.strokeRect(x: bx, y: y, w: bubbleW, h: bubbleH, color: border, thickness: 1)

                if !lowContrastOnly {
                    for line in 0..<lineCount {
                        let lineW = max(28, bubbleW - 22 - Int(deterministicHash(msgIdx * 43 + line * 13) % 48))
                        canvas.fillRect(
                            x: bx + 10,
                            y: y + 10 + line * 14,
                            w: min(lineW, bubbleW - 20),
                            h: 6,
                            color: RGBA8Color(hex: 0x374151)
                        )
                    }
                }
            }

            let gap = 20 + Int((hHash >> 20) % 14)
            y += bubbleH + gap
            msgIdx += 1
        }

        return canvas.toPixelBuffer()
    }

    /// Generates a dark-theme IDE/Terminal document with a line-number gutter and repeating indented code lines.
    private func makeIDEDocument(width: Int, height: Int, lineHeight: Int = 22) -> PixelBuffer {
        var canvas = SyntheticCanvas(width: width, height: height, fill: RGBA8Color(hex: 0x181C24))
        let gutterWidth = 44
        canvas.fillRect(x: 0, y: 0, w: gutterWidth, h: height, color: RGBA8Color(hex: 0x1F2430))
        canvas.fillRect(x: gutterWidth, y: 0, w: 1, h: height, color: RGBA8Color(hex: 0x2D3545))

        let tokenColors: [RGBA8Color] = [
            RGBA8Color(hex: 0x26B8AB),
            RGBA8Color(hex: 0xF5A524),
            RGBA8Color(hex: 0xCBD5E1),
            RGBA8Color(hex: 0x60A5FA),
            RGBA8Color(hex: 0xF87171)
        ]
        let indentPattern = [0, 1, 2, 2, 3, 2, 1, 2, 2, 1, 0, 1]

        let totalLines = height / lineHeight
        for line in 0..<totalLines {
            let y = line * lineHeight

            // Encode line index uniquely into gutter bit markers.
            for bit in 0..<8 {
                if ((line + 1) & (1 << bit)) != 0 {
                    let gx = 6 + (bit % 4) * 8
                    let gy = y + 4 + (bit / 4) * 7
                    canvas.fillRect(x: gx, y: gy, w: 5, h: 4, color: RGBA8Color(hex: 0x64748B))
                }
            }

            // Repeating code indentation with unique token lengths and syntax colors per line.
            let indentLevel = indentPattern[line % indentPattern.count]
            var x = gutterWidth + 10 + indentLevel * 18
            let tokenCount = 2 + Int(deterministicHash(line * 41 + 9) % 4)
            for t in 0..<tokenCount {
                let h = deterministicHash(line * 193 + t * 29 + 5)
                let tokenW = 14 + Int(h % 44)
                if x + tokenW >= width - 12 { break }
                let color = tokenColors[Int((h >> 12) % UInt64(tokenColors.count))]
                canvas.fillRect(x: x, y: y + 6, w: tokenW, h: 9, color: color)
                x += tokenW + 6 + Int((h >> 20) % 8)
            }
        }

        return canvas.toPixelBuffer()
    }

    private func overlayBlinkingCursor(
        on frame: PixelBuffer,
        x: Int = 112,
        y: Int = 158,
        w: Int = 8,
        h: Int = 16
    ) -> PixelBuffer {
        var canvas = SyntheticCanvas(width: frame.width, height: frame.height)
        canvas.bytes = frame.bytes
        canvas.fillRect(x: x, y: y, w: w, h: h, color: RGBA8Color(hex: 0x2ED3C4))
        return canvas.toPixelBuffer()
    }

    // MARK: - StickyBandDetector Tests

    func testStickyBandDetectorFindsHeaderFooterAndScrollbar() {
        let body = makeRichDocument(width: 320, height: 1000)
        let frame0 = makeWebPageFrame(bodyDocument: body, scrollOffsetY: 0)
        let frame1 = makeWebPageFrame(bodyDocument: body, scrollOffsetY: 85)

        let detector = StickyBandDetector()
        let analysis = detector.analyze(previous: frame0, current: frame1)

        XCTAssertFalse(analysis.isIdenticalFrame)
        XCTAssertEqual(analysis.bands.topHeight, 60)
        XCTAssertEqual(analysis.bands.bottomHeight, 40)
        XCTAssertEqual(analysis.bands.rightScrollbarWidth, 12)
        XCTAssertEqual(detector.detect(previous: frame0, current: frame1), analysis.bands)
    }

    func testStickyBandDetectorHandlesIdenticalFrameGracefully() {
        let body = makeRichDocument(width: 300, height: 600)
        let frame = makeWebPageFrame(bodyDocument: body, scrollOffsetY: 20)

        let detector = StickyBandDetector()
        let analysis = detector.analyze(previous: frame, current: frame)

        XCTAssertTrue(analysis.isIdenticalFrame)
        XCTAssertEqual(analysis.bands, .zero)
        XCTAssertEqual(analysis.meanFrameDifference, 0.0, accuracy: 1e-9)
    }

    func testStickyBandDetectorTreatsBlinkingCursorOnlyAsIdentical() {
        let ideDoc = makeIDEDocument(width: 360, height: 600)
        let baseFrame = ideDoc.cropped(x: 0, y: 0, width: 360, height: 396)
        let cursorFrame = overlayBlinkingCursor(on: baseFrame)

        let analysis = StickyBandDetector().analyze(previous: baseFrame, current: cursorFrame)

        XCTAssertTrue(analysis.isIdenticalFrame)
        XCTAssertEqual(analysis.bands, .zero)
    }

    func testStickyBandDetectorCapsExtremeStationaryBands() {
        let body = makeRichDocument(width: 320, height: 900)
        // Construct frames where 150px top, 150px bottom (each > height/3 of 360), and 48px right are stationary.
        let frame0 = makeWebPageFrame(
            bodyDocument: body,
            scrollOffsetY: 0,
            viewportHeight: 360,
            stickyTop: 150,
            stickyBottom: 150,
            scrollbarWidth: 48,
            includeFloatingBadge: false
        )
        let frame1 = makeWebPageFrame(
            bodyDocument: body,
            scrollOffsetY: 40,
            viewportHeight: 360,
            stickyTop: 150,
            stickyBottom: 150,
            scrollbarWidth: 48,
            includeFloatingBadge: false
        )

        let bands = StickyBandDetector().detect(previous: frame0, current: frame1)

        XCTAssertLessThanOrEqual(bands.topHeight, 360 / 3)
        XCTAssertLessThanOrEqual(bands.bottomHeight, 360 / 3)
        XCTAssertLessThanOrEqual(bands.rightScrollbarWidth, min(28, 320 / 8))
    }

    func testStickyBandDetectorHandlesEmptyAndMismatchedBuffers() {
        let detector = StickyBandDetector()
        let empty = PixelBuffer(width: 0, height: 0, bytes: [])
        let a = PixelBuffer.solidRGBA(width: 100, height: 100, r: 50, g: 50, b: 50)
        let b = PixelBuffer.solidRGBA(width: 120, height: 100, r: 50, g: 50, b: 50)

        XCTAssertEqual(detector.detect(previous: empty, current: a), .zero)
        XCTAssertEqual(detector.detect(previous: a, current: b), .zero)
    }

    // MARK: - StripAligner Tests

    func testStripAlignerExactDisplacementAcrossScrollSpeeds() {
        let doc = makeRichDocument(width: 280, height: 1000)
        let aligner = StripAligner()
        let viewportH = 360
        let frame0 = doc.cropped(x: 0, y: 0, width: 280, height: viewportH)

        for expectedDelta in [14, 57, 128, 210] {
            let frame1 = doc.cropped(x: 0, y: expectedDelta, width: 280, height: viewportH)
            let result = aligner.align(previous: frame0, current: frame1)

            XCTAssertFalse(result.isIdenticalFrame, "Shift \(expectedDelta) should not be identical")
            XCTAssertEqual(result.deltaY, expectedDelta, "Expected exact deltaY \(expectedDelta)")
            XCTAssertGreaterThanOrEqual(result.confidence, 0.95)
            XCTAssertEqual(result.matchedActiveBand, 0..<viewportH)
        }
    }

    func testStripAlignerIdenticalFrameReturnsZeroDelta() {
        let doc = makeRichDocument(width: 260, height: 400)
        let result = StripAligner().align(previous: doc, current: doc)

        XCTAssertTrue(result.isIdenticalFrame)
        XCTAssertEqual(result.deltaY, 0)
        XCTAssertEqual(result.confidence, 1.0, accuracy: 1e-9)
    }

    func testStripAlignerLowConfidenceGuardOnUnrelatedBlankAndPeriodicFrames() {
        let aligner = StripAligner()

        // 1. Completely unrelated / jumped frames with zero vertical overlap
        let docA = makeRichDocument(width: 260, height: 360, seedOffset: 1)
        let docB = makeRichDocument(width: 260, height: 360, seedOffset: 99)
        let unrelatedResult = aligner.align(previous: docA, current: docB)
        XCTAssertFalse(unrelatedResult.isIdenticalFrame)
        XCTAssertLessThan(unrelatedResult.confidence, aligner.minConfidence)

        // 2. Uniform featureless brightness shift (no texture to disambiguate shift)
        let flatLight = PixelBuffer.solidRGBA(width: 200, height: 300, r: 220, g: 220, b: 220)
        let flatDark = PixelBuffer.solidRGBA(width: 200, height: 300, r: 160, g: 160, b: 160)
        let flatResult = aligner.align(previous: flatLight, current: flatDark)
        XCTAssertFalse(flatResult.isIdenticalFrame)
        XCTAssertLessThan(flatResult.confidence, aligner.minConfidence)

        // 3. Strictly periodic repeating stripes shifted by a non-period offset (ambiguous across multiple periods: 10, 38, 66...)
        var stripeCanvas = SyntheticCanvas(width: 220, height: 500, fill: RGBA8Color(hex: 0xFFFFFF))
        for y in 0..<500 {
            let phase = y % 28
            let color: RGBA8Color = phase < 14 ? RGBA8Color(hex: 0x1E293B) : RGBA8Color(hex: 0xE2E8F0)
            stripeCanvas.fillRect(x: 0, y: y, w: 220, h: 1, color: color)
        }
        let stripeDoc = stripeCanvas.toPixelBuffer()
        let p0 = stripeDoc.cropped(x: 0, y: 0, width: 220, height: 320)
        let p1 = stripeDoc.cropped(x: 0, y: 10, width: 220, height: 320)
        let periodicResult = aligner.align(previous: p0, current: p1)
        XCTAssertFalse(periodicResult.isIdenticalFrame)
        XCTAssertLessThan(periodicResult.confidence, aligner.minConfidence)
    }

    // MARK: - Scenario 1: Smooth & Variable-Speed Downward Scrolling

    func testSmoothAndVariableSpeedScrollingMatchesGroundTruthExactly() {
        let width = 280
        let viewportH = 360
        let steps = [48, 112, 65, 140, 33, 95]
        let totalScroll = steps.reduce(0, +)
        let groundTruthHeight = viewportH + totalScroll
        let doc = makeRichDocument(width: width, height: groundTruthHeight + 40)

        let session = ScrollStitchSession()
        var offset = 0
        let initialProgress = session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        XCTAssertEqual(initialProgress.frameCount, 1)
        XCTAssertEqual(initialProgress.totalHeightPixels, viewportH)
        XCTAssertNil(initialProgress.shouldStopReason)

        for step in steps {
            offset += step
            let frame = doc.cropped(x: 0, y: offset, width: width, height: viewportH)
            let progress = session.appendFrame(frame)
            XCTAssertEqual(progress.lastDeltaY, step)
            XCTAssertGreaterThanOrEqual(progress.lastConfidence, 0.95)
            XCTAssertFalse(progress.lowConfidenceWarning)
            XCTAssertNil(progress.shouldStopReason)
        }

        let finalProgress = session.currentProgress()
        XCTAssertEqual(finalProgress.frameCount, steps.count + 1)
        XCTAssertEqual(finalProgress.totalHeightPixels, groundTruthHeight)

        let stitched = session.composeFinalImage()
        let expected = doc.cropped(x: 0, y: 0, width: width, height: groundTruthHeight)
        XCTAssertEqual(stitched, expected)
    }

    // MARK: - Scenario 2: Web Page with Sticky Header + Sticky Footer + Scrollbar + Corner Badge

    func testWebPageStickyHeaderFooterScrollbarAndFloatingBadge() {
        let width = 320
        let viewportH = 400
        let stickyTop = 60
        let stickyBottom = 40
        let scrollbarW = 12
        let activeH = viewportH - stickyTop - stickyBottom
        let steps = [73, 94, 118, 62]
        let totalScroll = steps.reduce(0, +)
        let expectedBodyHeight = activeH + totalScroll
        let expectedFinalHeight = stickyTop + expectedBodyHeight + stickyBottom

        let bodyDoc = makeRichDocument(width: width, height: expectedBodyHeight + 80, seedOffset: 3)
        let session = ScrollStitchSession()

        var offset = 0
        let firstFrame = makeWebPageFrame(
            bodyDocument: bodyDoc,
            scrollOffsetY: offset,
            viewportHeight: viewportH,
            stickyTop: stickyTop,
            stickyBottom: stickyBottom,
            scrollbarWidth: scrollbarW,
            includeFloatingBadge: true
        )
        session.appendFrame(firstFrame)

        var lastFrame = firstFrame
        for step in steps {
            offset += step
            let frame = makeWebPageFrame(
                bodyDocument: bodyDoc,
                scrollOffsetY: offset,
                viewportHeight: viewportH,
                stickyTop: stickyTop,
                stickyBottom: stickyBottom,
                scrollbarWidth: scrollbarW,
                includeFloatingBadge: true
            )
            let progress = session.appendFrame(frame)
            XCTAssertEqual(progress.lastDeltaY, step, "Failed exact scroll delta \(step) on webpage with sticky bars & FAB")
            XCTAssertEqual(progress.detectedStickyTop, stickyTop)
            XCTAssertEqual(progress.detectedStickyBottom, stickyBottom)
            XCTAssertFalse(progress.lowConfidenceWarning)
            lastFrame = frame
        }

        XCTAssertEqual(session.detectedStickyBands.rightScrollbarWidth, scrollbarW)
        XCTAssertEqual(session.currentProgress().totalHeightPixels, expectedFinalHeight)

        guard let stitched = session.composeFinalImage() else {
            return XCTFail("Expected stitched image")
        }
        XCTAssertEqual(stitched.width, width)
        XCTAssertEqual(stitched.height, expectedFinalHeight)

        // Sticky header appears ONCE at the very top.
        let stitchedHeader = stitched.cropped(x: 0, y: 0, width: width, height: stickyTop)
        let expectedHeader = firstFrame.cropped(x: 0, y: 0, width: width, height: stickyTop)
        XCTAssertEqual(stitchedHeader, expectedHeader)

        // Sticky footer appears ONCE at the very bottom.
        let stitchedFooter = stitched.cropped(
            x: 0,
            y: expectedFinalHeight - stickyBottom,
            width: width,
            height: stickyBottom
        )
        let expectedFooter = lastFrame.cropped(
            x: 0,
            y: viewportH - stickyBottom,
            width: width,
            height: stickyBottom
        )
        XCTAssertEqual(stitchedFooter, expectedFooter)

        // Active scrollable region left of the floating corner badge & scrollbar matches ground truth pixel-for-pixel
        // (proving zero duplication of header or footer and zero seam drift).
        let cleanRegionWidth = 256
        let stitchedActive = stitched.cropped(
            x: 0,
            y: stickyTop,
            width: cleanRegionWidth,
            height: expectedBodyHeight
        )
        let expectedActive = bodyDoc.cropped(
            x: 0,
            y: 0,
            width: cleanRegionWidth,
            height: expectedBodyHeight
        )
        XCTAssertEqual(stitchedActive, expectedActive)
    }

    func testStickyBottomRefinementBackfillsWithoutGap() {
        let width = 300
        let viewportH = 380
        let stickyTop = 50
        let trueStickyBottom = 40
        let activeH = viewportH - stickyTop - trueStickyBottom // 290

        // Build body doc where rows just above the footer on frame 0 and frame 1 happen to be identical solid white,
        // temporarily over-estimating stickyBottom before frame 2 reveals real content down to activeBottom.
        var baseCanvas = SyntheticCanvas(width: width, height: 900, fill: RGBA8Color(hex: 0xFFFFFF))
        let rich = makeRichDocument(width: width, height: 900, seedOffset: 7)
        baseCanvas.blit(from: rich, srcY: 0, dstY: 0, height: 900)
        // Blank out the bottom 18 rows of active region in frame 0 (272..<290) and frame 1 (352..<370).
        baseCanvas.fillRect(x: 0, y: activeH - 18, w: width, h: 18, color: RGBA8Color(hex: 0xFFFFFF))
        baseCanvas.fillRect(x: 0, y: activeH + 80 - 18, w: width, h: 18, color: RGBA8Color(hex: 0xFFFFFF))
        let bodyDoc = baseCanvas.toPixelBuffer()

        let session = ScrollStitchSession()
        let f0 = makeWebPageFrame(
            bodyDocument: bodyDoc,
            scrollOffsetY: 0,
            viewportHeight: viewportH,
            stickyTop: stickyTop,
            stickyBottom: trueStickyBottom,
            scrollbarWidth: 0,
            includeFloatingBadge: false
        )
        let f1 = makeWebPageFrame(
            bodyDocument: bodyDoc,
            scrollOffsetY: 80,
            viewportHeight: viewportH,
            stickyTop: stickyTop,
            stickyBottom: trueStickyBottom,
            scrollbarWidth: 0,
            includeFloatingBadge: false
        )
        let f2 = makeWebPageFrame(
            bodyDocument: bodyDoc,
            scrollOffsetY: 170,
            viewportHeight: viewportH,
            stickyTop: stickyTop,
            stickyBottom: trueStickyBottom,
            scrollbarWidth: 0,
            includeFloatingBadge: false
        )

        session.appendFrame(f0)
        let p1 = session.appendFrame(f1)
        XCTAssertEqual(p1.lastDeltaY, 80)
        XCTAssertGreaterThan(p1.detectedStickyBottom, trueStickyBottom)

        let p2 = session.appendFrame(f2)
        XCTAssertEqual(p2.lastDeltaY, 90)
        XCTAssertEqual(p2.detectedStickyBottom, trueStickyBottom)

        let expectedBodyH = activeH + 170
        let expectedTotalH = stickyTop + expectedBodyH + trueStickyBottom
        guard let stitched = session.composeFinalImage() else {
            return XCTFail("Expected composed image")
        }
        XCTAssertEqual(stitched.height, expectedTotalH)
        XCTAssertEqual(
            stitched.cropped(x: 0, y: stickyTop, width: width, height: expectedBodyH),
            bodyDoc.cropped(x: 0, y: 0, width: width, height: expectedBodyH)
        )
    }

    // MARK: - Scenario 3: Chat Log with Light-Gray Background & Spaced Message Bubbles

    func testChatLogLightGraySpacedBubblesStitchesWithoutDrift() {
        let width = 320
        let viewportH = 380
        let steps = [62, 88, 74, 95, 58]
        let totalScroll = steps.reduce(0, +)
        let expectedHeight = viewportH + totalScroll
        let chatDoc = makeChatLogDocument(width: width, height: expectedHeight + 80, lowContrastOnly: false)

        let session = ScrollStitchSession()
        var offset = 0
        session.appendFrame(chatDoc.cropped(x: 0, y: 0, width: width, height: viewportH))

        for step in steps {
            offset += step
            let progress = session.appendFrame(chatDoc.cropped(x: 0, y: offset, width: width, height: viewportH))
            XCTAssertEqual(progress.lastDeltaY, step, "Chat log alignment drifted at step \(step)")
            XCTAssertGreaterThanOrEqual(progress.lastConfidence, 0.90)
            XCTAssertFalse(progress.lowConfidenceWarning)
        }

        let stitched = session.composeFinalImage()
        let expected = chatDoc.cropped(x: 0, y: 0, width: width, height: expectedHeight)
        XCTAssertEqual(stitched, expected)
    }

    func testLowTextureFaintChatBubblesStitchesCleanly() {
        let width = 300
        let viewportH = 360
        let steps = [55, 78, 64]
        let totalScroll = steps.reduce(0, +)
        let expectedHeight = viewportH + totalScroll
        let faintDoc = makeChatLogDocument(width: width, height: expectedHeight + 80, lowContrastOnly: true)

        let session = ScrollStitchSession()
        var offset = 0
        session.appendFrame(faintDoc.cropped(x: 0, y: 0, width: width, height: viewportH))

        for step in steps {
            offset += step
            let progress = session.appendFrame(faintDoc.cropped(x: 0, y: offset, width: width, height: viewportH))
            XCTAssertEqual(progress.lastDeltaY, step)
            XCTAssertFalse(progress.lowConfidenceWarning)
        }

        XCTAssertEqual(
            session.composeFinalImage(),
            faintDoc.cropped(x: 0, y: 0, width: width, height: expectedHeight)
        )
    }

    // MARK: - Scenario 4: IDE / Terminal with Blinking Cursor & Repeating Indented Code Lines

    func testIDETerminalWithBlinkingCursorAndRepeatingIndentation() {
        let width = 360
        let viewportH = 396 // 18 lines at 22px each
        let steps = [44, 66, 53, 88, 37] // mix of exact line multiples and fractional offsets
        let totalScroll = steps.reduce(0, +)
        let expectedHeight = viewportH + totalScroll
        let ideDoc = makeIDEDocument(width: width, height: expectedHeight + 80, lineHeight: 22)

        let session = ScrollStitchSession()
        var offset = 0
        let firstRaw = ideDoc.cropped(x: 0, y: 0, width: width, height: viewportH)
        session.appendFrame(overlayBlinkingCursor(on: firstRaw))

        for (index, step) in steps.enumerated() {
            offset += step
            let raw = ideDoc.cropped(x: 0, y: offset, width: width, height: viewportH)
            // Toggle cursor OFF on odd frames, ON on even frames
            let frame = (index % 2 == 0) ? raw : overlayBlinkingCursor(on: raw)
            let progress = session.appendFrame(frame)

            XCTAssertEqual(progress.lastDeltaY, step, "IDE alignment drifted at step \(step)")
            XCTAssertGreaterThanOrEqual(progress.lastConfidence, 0.95)
            XCTAssertFalse(progress.lowConfidenceWarning)
        }

        guard let stitched = session.composeFinalImage() else {
            return XCTFail("Expected stitched IDE output")
        }
        XCTAssertEqual(stitched.height, expectedHeight)

        // Line-number gutter and code columns left of the cursor x=112 match ground truth pixel-for-pixel.
        XCTAssertEqual(
            stitched.cropped(x: 0, y: 0, width: 108, height: expectedHeight),
            ideDoc.cropped(x: 0, y: 0, width: 108, height: expectedHeight)
        )
        // Code columns right of the cursor (x >= 124) also match ground truth pixel-for-pixel.
        XCTAssertEqual(
            stitched.cropped(x: 124, y: 0, width: width - 124, height: expectedHeight),
            ideDoc.cropped(x: 124, y: 0, width: width - 124, height: expectedHeight)
        )
    }

    // MARK: - Bottom-Out & Guardrails

    func testBottomOutDetectionAfterConsecutiveIdenticalFrames() {
        let width = 240
        let viewportH = 320
        let doc = makeRichDocument(width: width, height: 800)
        let config = ScrollCaptureConfig(bottomOutConsecutiveFrames: 3)
        let session = ScrollStitchSession(config: config)

        session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        session.appendFrame(doc.cropped(x: 0, y: 80, width: width, height: viewportH))
        let bottomFrame = doc.cropped(x: 0, y: 160, width: width, height: viewportH)
        let pScroll = session.appendFrame(bottomFrame)
        XCTAssertEqual(pScroll.totalHeightPixels, viewportH + 160)
        XCTAssertNil(pScroll.shouldStopReason)

        let dup1 = session.appendFrame(bottomFrame)
        XCTAssertNil(dup1.shouldStopReason)
        XCTAssertEqual(dup1.lastDeltaY, 0)

        let dup2 = session.appendFrame(bottomFrame)
        XCTAssertNil(dup2.shouldStopReason)

        let dup3 = session.appendFrame(bottomFrame)
        XCTAssertEqual(dup3.shouldStopReason, .bottomReached)
        XCTAssertEqual(dup3.totalHeightPixels, viewportH + 160)

        // Further frames after stopping are safely ignored.
        let afterStop = session.appendFrame(doc.cropped(x: 0, y: 240, width: width, height: viewportH))
        XCTAssertEqual(afterStop.shouldStopReason, .bottomReached)
        XCTAssertEqual(afterStop.frameCount, dup3.frameCount)
        XCTAssertEqual(afterStop.totalHeightPixels, viewportH + 160)
    }

    func testBottomOutDetectionWorksEvenWithBlinkingCursor() {
        let ideDoc = makeIDEDocument(width: 360, height: 700)
        let config = ScrollCaptureConfig(bottomOutConsecutiveFrames: 3)
        let session = ScrollStitchSession(config: config)

        session.appendFrame(ideDoc.cropped(x: 0, y: 0, width: 360, height: 396))
        let bottomRaw = ideDoc.cropped(x: 0, y: 88, width: 360, height: 396)
        let bottomCursor = overlayBlinkingCursor(on: bottomRaw)
        session.appendFrame(bottomRaw)

        let b1 = session.appendFrame(bottomCursor)
        XCTAssertNil(b1.shouldStopReason)
        let b2 = session.appendFrame(bottomRaw)
        XCTAssertNil(b2.shouldStopReason)
        let b3 = session.appendFrame(bottomCursor)
        XCTAssertEqual(b3.shouldStopReason, .bottomReached)
    }

    func testMaxHeightGuardrailEnforced() {
        let width = 240
        let viewportH = 360
        let maxHeight = 2_000
        let doc = makeRichDocument(width: width, height: 2_600)
        let config = ScrollCaptureConfig(maxHeightPixels: maxHeight, maxFrames: 100)
        let session = ScrollStitchSession(config: config)

        var lastProgress = session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        var offset = 0
        while lastProgress.shouldStopReason == nil && offset + 180 + viewportH <= doc.height {
            offset += 180
            lastProgress = session.appendFrame(doc.cropped(x: 0, y: offset, width: width, height: viewportH))
        }

        XCTAssertEqual(lastProgress.shouldStopReason, .maxHeightReached)
        XCTAssertLessThanOrEqual(lastProgress.totalHeightPixels, maxHeight)
        XCTAssertEqual(lastProgress.totalHeightPixels, maxHeight)

        let composed = session.composeFinalImage()
        XCTAssertEqual(composed?.height, maxHeight)
        XCTAssertEqual(composed, doc.cropped(x: 0, y: 0, width: width, height: maxHeight))
    }

    func testMaxFramesGuardrailEnforced() {
        let width = 240
        let viewportH = 300
        let doc = makeRichDocument(width: width, height: 1_500)
        let config = ScrollCaptureConfig(maxHeightPixels: 10_000, maxFrames: 10)
        let session = ScrollStitchSession(config: config)

        var progress = session.currentProgress()
        for i in 0..<12 {
            progress = session.appendFrame(doc.cropped(x: 0, y: i * 65, width: width, height: viewportH))
        }

        XCTAssertEqual(progress.shouldStopReason, .maxFramesReached)
        XCTAssertEqual(progress.frameCount, 10)
        XCTAssertEqual(progress.totalHeightPixels, viewportH + 9 * 65)
    }

    func testMaxMemoryGuardrailEnforced() {
        let width = 250
        let viewportH = 400 // 250 * 400 * 4 = 400,000 bytes RGBA + 100,000 bytes Luma8 working buffers = 500,000 bytes
        let workingBufferBytes = (width * viewportH * 4) + (width * viewportH)
        let maxStripBytes = 1_000_000 // 1,000 rows max (1,000 bytes/row)
        let maxMemoryBytes = maxStripBytes + workingBufferBytes
        let doc = makeRichDocument(width: width, height: 1_600)

        var config = ScrollCaptureConfig(maxHeightPixels: 10_000, maxFrames: 100)
        config.maxMemoryBytes = maxMemoryBytes
        let session = ScrollStitchSession(config: config)

        var lastProgress = session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        XCTAssertEqual(lastProgress.estimatedMemoryBytes, (width * viewportH * 4) + workingBufferBytes)
        var offset = 0
        while lastProgress.shouldStopReason == nil && offset + 180 + viewportH <= doc.height {
            offset += 180
            lastProgress = session.appendFrame(doc.cropped(x: 0, y: offset, width: width, height: viewportH))
        }

        XCTAssertEqual(lastProgress.shouldStopReason, .maxMemoryReached)
        XCTAssertLessThanOrEqual(lastProgress.estimatedMemoryBytes, maxMemoryBytes)
        XCTAssertEqual(lastProgress.estimatedMemoryBytes, maxMemoryBytes)
        XCTAssertEqual(lastProgress.totalHeightPixels, 1_000)
        XCTAssertEqual(session.composeFinalImage()?.byteCount, maxStripBytes)
    }

    func testLowConfidenceFrameIsSkippedWithoutCorruptingSession() {
        let width = 260
        let viewportH = 340
        let doc = makeRichDocument(width: width, height: 900, seedOffset: 10)
        let glitchFrame = makeRichDocument(width: width, height: viewportH, seedOffset: 777)

        let session = ScrollStitchSession()
        session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        let p1 = session.appendFrame(doc.cropped(x: 0, y: 70, width: width, height: viewportH))
        XCTAssertEqual(p1.acceptedStripCount, 2)

        // Inject an unrelated frame — must warn and skip without corrupting last anchor.
        let pGlitch = session.appendFrame(glitchFrame)
        XCTAssertTrue(pGlitch.lowConfidenceWarning)
        XCTAssertEqual(pGlitch.lastDeltaY, 0)
        XCTAssertEqual(pGlitch.acceptedStripCount, 2)
        XCTAssertEqual(pGlitch.totalHeightPixels, viewportH + 70)

        // Next valid frame seamlessly resumes from previous anchor.
        let pRecover = session.appendFrame(doc.cropped(x: 0, y: 150, width: width, height: viewportH))
        XCTAssertFalse(pRecover.lowConfidenceWarning)
        XCTAssertEqual(pRecover.lastDeltaY, 80)
        XCTAssertEqual(pRecover.totalHeightPixels, viewportH + 150)

        XCTAssertEqual(
            session.composeFinalImage(),
            doc.cropped(x: 0, y: 0, width: width, height: viewportH + 150)
        )
    }

    // MARK: - Post-Capture Trimming, Preview Thumbnail, Reset & Safety

    func testPostCaptureTrimTopAndBottomPixels() {
        let width = 260
        let viewportH = 320
        let doc = makeRichDocument(width: width, height: 800, seedOffset: 21)

        let session = ScrollStitchSession()
        session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        session.appendFrame(doc.cropped(x: 0, y: 90, width: width, height: viewportH))
        session.appendFrame(doc.cropped(x: 0, y: 190, width: width, height: viewportH))

        guard let full = session.composeFinalImage() else {
            return XCTFail("Expected full stitched image")
        }
        XCTAssertEqual(full.height, viewportH + 190)

        let trimmed = session.composeFinalImage(trimTopPixels: 35, trimBottomPixels: 45)
        let expectedTrimmed = full.cropped(x: 0, y: 35, width: width, height: full.height - 80)
        XCTAssertEqual(trimmed, expectedTrimmed)

        // Over-trimming beyond total height returns nil cleanly.
        XCTAssertNil(session.composeFinalImage(trimTopPixels: 300, trimBottomPixels: 300))
    }

    func testBuildPreviewThumbnailPreservesAspectRatioAndContent() {
        let width = 320
        let viewportH = 400
        let body = makeRichDocument(width: width, height: 1_000, seedOffset: 42)

        let session = ScrollStitchSession()
        session.appendFrame(makeWebPageFrame(bodyDocument: body, scrollOffsetY: 0, viewportHeight: viewportH))
        session.appendFrame(makeWebPageFrame(bodyDocument: body, scrollOffsetY: 100, viewportHeight: viewportH))
        session.appendFrame(makeWebPageFrame(bodyDocument: body, scrollOffsetY: 220, viewportHeight: viewportH))

        guard let full = session.composeFinalImage(),
              let thumb = session.buildPreviewThumbnail(maxWidth: 160) else {
            return XCTFail("Expected both composed image and preview thumbnail")
        }

        let expectedThumbH = Int((Double(full.height) * 160.0 / Double(width)).rounded())
        XCTAssertEqual(thumb.width, 160)
        XCTAssertEqual(thumb.height, expectedThumbH)
        XCTAssertEqual(thumb.format, .rgba8)

        // Thumbnail matches PixelBuffer.downsampled(maxWidth:) directly without full-canvas allocation.
        XCTAssertEqual(thumb, full.downsampled(maxWidth: 160))
    }

    func testMismatchedAndEmptyFramesAreIgnoredSafelyAndResetClearsState() {
        let doc = makeRichDocument(width: 240, height: 600)
        let session = ScrollStitchSession()

        // Empty frame before initialization
        let pEmpty = session.appendFrame(PixelBuffer(width: 0, height: 0, bytes: []))
        XCTAssertEqual(pEmpty.frameCount, 0)
        XCTAssertNil(session.composeFinalImage())
        XCTAssertNil(session.buildPreviewThumbnail())

        // Valid first frame
        let f0 = doc.cropped(x: 0, y: 0, width: 240, height: 300)
        session.appendFrame(f0)

        // Mismatched width, height, and pixel format must be ignored safely
        let wrongWidth = PixelBuffer.solidRGBA(width: 200, height: 300, r: 10, g: 20, b: 30)
        let wrongHeight = PixelBuffer.solidRGBA(width: 240, height: 280, r: 10, g: 20, b: 30)
        let wrongFormat = f0.toLuma8()

        XCTAssertEqual(session.appendFrame(wrongWidth).frameCount, 1)
        XCTAssertEqual(session.appendFrame(wrongHeight).frameCount, 1)
        XCTAssertEqual(session.appendFrame(wrongFormat).frameCount, 1)

        // User finish marks stop reason
        let finished = session.markUserFinished()
        XCTAssertEqual(finished.shouldStopReason, .userFinished)

        // Reset clears all accumulated state for clean reuse
        session.reset()
        let resetProgress = session.currentProgress()
        XCTAssertEqual(resetProgress.frameCount, 0)
        XCTAssertEqual(resetProgress.acceptedStripCount, 0)
        XCTAssertEqual(resetProgress.totalHeightPixels, 0)
        XCTAssertNil(resetProgress.shouldStopReason)
        XCTAssertNil(session.composeFinalImage())

        // Session works normally again after reset
        let reused = session.appendFrame(f0)
        XCTAssertEqual(reused.frameCount, 1)
        XCTAssertEqual(reused.totalHeightPixels, 300)
    }

    // MARK: - P0/P1 Remediation Stitching Tests

    func testUpwardScrollingRecoveryWithoutCorruption() {
        let width = 280
        let viewportH = 360
        let doc = makeRichDocument(width: width, height: 900, seedOffset: 31)
        let session = ScrollStitchSession()

        session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        let p1 = session.appendFrame(doc.cropped(x: 0, y: 80, width: width, height: viewportH))
        let p2 = session.appendFrame(doc.cropped(x: 0, y: 160, width: width, height: viewportH))
        XCTAssertEqual(p1.lastDeltaY, 80)
        XCTAssertEqual(p2.lastDeltaY, 80)
        XCTAssertEqual(p2.totalHeightPixels, viewportH + 160)
        let stripsBeforeUpward = p2.acceptedStripCount

        // Scroll upward (negative delta relative to anchor y=160) -> must refuse blind stitch without corrupting anchor
        let pUp1 = session.appendFrame(doc.cropped(x: 0, y: 100, width: width, height: viewportH))
        XCTAssertEqual(pUp1.lastDeltaY, 0)
        XCTAssertEqual(pUp1.acceptedStripCount, stripsBeforeUpward)
        XCTAssertEqual(pUp1.totalHeightPixels, viewportH + 160)
        XCTAssertTrue(pUp1.lowConfidenceWarning)

        let pUp2 = session.appendFrame(doc.cropped(x: 0, y: 40, width: width, height: viewportH))
        XCTAssertEqual(pUp2.lastDeltaY, 0)
        XCTAssertEqual(pUp2.acceptedStripCount, stripsBeforeUpward)
        XCTAssertEqual(pUp2.totalHeightPixels, viewportH + 160)

        // Resume downward scrolling past anchor y=160 -> aligns cleanly and matches ground truth pixel-for-pixel
        let pDown = session.appendFrame(doc.cropped(x: 0, y: 240, width: width, height: viewportH))
        XCTAssertFalse(pDown.lowConfidenceWarning)
        XCTAssertEqual(pDown.lastDeltaY, 80)
        XCTAssertEqual(pDown.totalHeightPixels, viewportH + 240)
        XCTAssertEqual(
            session.composeFinalImage(),
            doc.cropped(x: 0, y: 0, width: width, height: viewportH + 240)
        )
    }

    func testMovingScrollbarThumbDoesNotBreakStickyOrStitching() {
        let width = 320
        let viewportH = 400
        let stickyTop = 60
        let stickyBottom = 40
        let scrollbarW = 12
        let activeH = viewportH - stickyTop - stickyBottom
        let steps = [70, 90, 85, 75]
        let totalScroll = steps.reduce(0, +)
        let expectedBodyHeight = activeH + totalScroll
        let bodyDoc = makeRichDocument(width: width, height: expectedBodyHeight + 80, seedOffset: 55)

        func makeMovingThumbFrame(scrollOffsetY: Int) -> PixelBuffer {
            var base = makeWebPageFrame(
                bodyDocument: bodyDoc,
                scrollOffsetY: scrollOffsetY,
                viewportHeight: viewportH,
                stickyTop: stickyTop,
                stickyBottom: stickyBottom,
                scrollbarWidth: 0,
                includeFloatingBadge: false
            )
            var canvas = SyntheticCanvas(width: width, height: viewportH)
            canvas.bytes = base.bytes
            let sbX = width - scrollbarW
            canvas.fillRect(x: sbX, y: stickyTop, w: scrollbarW, h: activeH, color: RGBA8Color(hex: 0xE2E8F0))
            let thumbH = 48
            let maxThumbTravel = max(1, activeH - thumbH - 8)
            let thumbOffset = min(maxThumbTravel, (scrollOffsetY * maxThumbTravel) / max(1, totalScroll))
            canvas.fillRect(
                x: sbX + 2,
                y: stickyTop + 4 + thumbOffset,
                w: scrollbarW - 4,
                h: thumbH,
                color: RGBA8Color(hex: 0x64748B)
            )
            base = canvas.toPixelBuffer()
            return base
        }

        let session = ScrollStitchSession()
        var offset = 0
        session.appendFrame(makeMovingThumbFrame(scrollOffsetY: 0))
        for step in steps {
            offset += step
            let progress = session.appendFrame(makeMovingThumbFrame(scrollOffsetY: offset))
            XCTAssertEqual(progress.lastDeltaY, step, "Moving scrollbar thumb must not cause scroll drift")
            XCTAssertEqual(progress.detectedStickyTop, stickyTop)
            XCTAssertEqual(progress.detectedStickyBottom, stickyBottom)
            XCTAssertFalse(progress.lowConfidenceWarning)
        }

        guard let stitched = session.composeFinalImage() else {
            return XCTFail("Expected stitched image")
        }
        let cleanW = width - scrollbarW
        XCTAssertEqual(
            stitched.cropped(x: 0, y: stickyTop, width: cleanW, height: expectedBodyHeight),
            bodyDoc.cropped(x: 0, y: 0, width: cleanW, height: expectedBodyHeight)
        )
    }

    func testDarkModeFixedTableHeaderWithSubtleLumaNoise() {
        let width = 340
        let viewportH = 380
        let tableHeaderH = 48
        let activeH = viewportH - tableHeaderH
        let steps = [54, 78, 66, 92]
        let totalScroll = steps.reduce(0, +)
        let darkBody = makeIDEDocument(width: width, height: activeH + totalScroll + 80, lineHeight: 22)

        func makeNoisyDarkTableFrame(scrollOffsetY: Int, frameSeed: Int) -> PixelBuffer {
            var canvas = SyntheticCanvas(width: width, height: viewportH, fill: RGBA8Color(hex: 0x161B22))
            canvas.blit(from: darkBody, srcY: scrollOffsetY, dstY: tableHeaderH, height: activeH)

            // Fixed dark table header (48px)
            canvas.fillRect(x: 0, y: 0, w: width, h: tableHeaderH, color: RGBA8Color(hex: 0x0D1117))
            canvas.fillRect(x: 14, y: 16, w: 68, h: 12, color: RGBA8Color(hex: 0x58A6FF))
            canvas.fillRect(x: 110, y: 16, w: 84, h: 12, color: RGBA8Color(hex: 0x8B949E))
            canvas.fillRect(x: 230, y: 16, w: 72, h: 12, color: RGBA8Color(hex: 0x26B8AB))
            canvas.fillRect(x: 0, y: tableHeaderH - 1, w: width, h: 1, color: RGBA8Color(hex: 0x30363D))

            // Inject subtle deterministic per-frame luma noise (frame-to-frame delta within ±2)
            for row in 0..<viewportH {
                let rowOff = row * width * 4
                for col in 0..<width {
                    let h = deterministicHash(row * 131 + col * 17 + frameSeed * 997)
                    let jitter = Int(h % 3) - 1 // -1...1 per frame => ±2 max frame-to-frame luma delta
                    let o = rowOff + col * 4
                    canvas.bytes[o] = UInt8(clamping: Int(canvas.bytes[o]) + jitter)
                    canvas.bytes[o + 1] = UInt8(clamping: Int(canvas.bytes[o + 1]) + jitter)
                    canvas.bytes[o + 2] = UInt8(clamping: Int(canvas.bytes[o + 2]) + jitter)
                }
            }
            return canvas.toPixelBuffer()
        }

        let session = ScrollStitchSession()
        var offset = 0
        session.appendFrame(makeNoisyDarkTableFrame(scrollOffsetY: 0, frameSeed: 1))
        for (idx, step) in steps.enumerated() {
            offset += step
            let progress = session.appendFrame(makeNoisyDarkTableFrame(scrollOffsetY: offset, frameSeed: idx + 2))
            XCTAssertEqual(progress.lastDeltaY, step, "Dark mode + ±2 noise drifted at step \(step)")
            XCTAssertFalse(progress.lowConfidenceWarning)
            XCTAssertGreaterThanOrEqual(progress.detectedStickyTop, tableHeaderH - 2)
            XCTAssertLessThanOrEqual(progress.detectedStickyTop, tableHeaderH + 2)
        }
        XCTAssertEqual(session.currentProgress().totalHeightPixels, viewportH + totalScroll)
    }

    func testExcludeStickyHeadersAndFootersFalseDisablesStickyDetectionAndStillDetectsBottomOut() {
        let width = 280
        let viewportH = 340
        let doc = makeRichDocument(width: width, height: 800, seedOffset: 61)
        let config = ScrollCaptureConfig(
            bottomOutConsecutiveFrames: 2,
            excludeStickyHeadersAndFooters: false
        )
        let session = ScrollStitchSession(config: config)

        session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        let p1 = session.appendFrame(doc.cropped(x: 0, y: 75, width: width, height: viewportH))
        let lastFrame = doc.cropped(x: 0, y: 165, width: width, height: viewportH)
        let p2 = session.appendFrame(lastFrame)

        XCTAssertEqual(p1.lastDeltaY, 75)
        XCTAssertEqual(p2.lastDeltaY, 90)
        XCTAssertEqual(p2.detectedStickyTop, 0)
        XCTAssertEqual(p2.detectedStickyBottom, 0)
        XCTAssertEqual(session.detectedStickyBands, .zero)

        let dup1 = session.appendFrame(lastFrame)
        XCTAssertNil(dup1.shouldStopReason)
        let dup2 = session.appendFrame(lastFrame)
        XCTAssertEqual(dup2.shouldStopReason, .bottomReached)

        XCTAssertEqual(
            session.composeFinalImage(),
            doc.cropped(x: 0, y: 0, width: width, height: viewportH + 165)
        )
    }

    func testAppendFrameIgnoreBottomOutPreventsManualPauseLockout() {
        let width = 260
        let viewportH = 320
        let doc = makeRichDocument(width: width, height: 800, seedOffset: 71)
        let config = ScrollCaptureConfig(maxFrames: 10, bottomOutConsecutiveFrames: 3)
        let session = ScrollStitchSession(config: config)

        session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH), ignoreBottomOut: true)
        let pauseFrame = doc.cropped(x: 0, y: 80, width: width, height: viewportH)
        let pScroll = session.appendFrame(pauseFrame, ignoreBottomOut: true)
        XCTAssertEqual(pScroll.lastDeltaY, 80)
        XCTAssertEqual(pScroll.frameCount, 2)
        XCTAssertEqual(pScroll.acceptedStripCount, 2)

        // Feed 12 identical frames with ignoreBottomOut: true (exceeds both bottomOut=3 and maxFrames=10)
        for _ in 0..<12 {
            let pPause = session.appendFrame(pauseFrame, ignoreBottomOut: true)
            XCTAssertNil(pPause.shouldStopReason, "Manual pauses must not trigger bottomReached or maxFramesReached")
            XCTAssertEqual(pPause.lastDeltaY, 0)
            XCTAssertEqual(pPause.acceptedStripCount, 2)
            XCTAssertEqual(pPause.frameCount, 2)
        }

        // Subsequent scroll resumes seamlessly
        let nextFrame = doc.cropped(x: 0, y: 170, width: width, height: viewportH)
        let pResume = session.appendFrame(nextFrame, ignoreBottomOut: true)
        XCTAssertEqual(pResume.lastDeltaY, 90)
        XCTAssertNil(pResume.shouldStopReason)
        XCTAssertEqual(
            session.composeFinalImage(),
            doc.cropped(x: 0, y: 0, width: width, height: viewportH + 170)
        )

        // Switching back to ignoreBottomOut: false still detects bottom-out after 3 identical frames
        XCTAssertNil(session.appendFrame(nextFrame, ignoreBottomOut: false).shouldStopReason)
        XCTAssertNil(session.appendFrame(nextFrame).shouldStopReason)
        XCTAssertEqual(session.appendFrame(nextFrame).shouldStopReason, .bottomReached)
    }

    func testBuildPreviewThumbnailMaxTailHeightSamplesTrailingWindow() {
        let width = 320
        let viewportH = 400
        let stickyTop = 60
        let stickyBottom = 40
        let body = makeRichDocument(width: width, height: 2_400, seedOffset: 83)

        let session = ScrollStitchSession()
        var offset = 0
        session.appendFrame(makeWebPageFrame(bodyDocument: body, scrollOffsetY: 0, viewportHeight: viewportH, stickyTop: stickyTop, stickyBottom: stickyBottom))
        for _ in 0..<16 {
            offset += 100
            session.appendFrame(makeWebPageFrame(bodyDocument: body, scrollOffsetY: offset, viewportHeight: viewportH, stickyTop: stickyTop, stickyBottom: stickyBottom))
        }

        guard let full = session.composeFinalImage() else {
            return XCTFail("Expected composed image")
        }
        XCTAssertEqual(full.height, viewportH + 1_600)

        guard let tailThumb = session.buildPreviewThumbnail(maxWidth: 180, maxTailHeight: 900) else {
            return XCTFail("Expected bounded tail preview thumbnail")
        }
        let expectedTailH = Int((900.0 * 180.0 / Double(width)).rounded())
        XCTAssertEqual(tailThumb.width, 180)
        XCTAssertEqual(tailThumb.height, expectedTailH)

        let expectedTailPixels = full
            .cropped(x: 0, y: full.height - 900, width: width, height: 900)
            .downsampled(maxWidth: 180)
        XCTAssertEqual(tailThumb, expectedTailPixels)

        // Tail limit >= full height matches full thumbnail
        XCTAssertEqual(
            session.buildPreviewThumbnail(maxWidth: 180, maxTailHeight: 5_000),
            session.buildPreviewThumbnail(maxWidth: 180)
        )
        // Non-positive tail height returns nil
        XCTAssertNil(session.buildPreviewThumbnail(maxWidth: 180, maxTailHeight: 0))
    }

    func testPostCaptureTrimEdgeCasesEqualExceedAndNegative() {
        let width = 240
        let viewportH = 300
        let doc = makeRichDocument(width: width, height: 600, seedOffset: 91)
        let session = ScrollStitchSession()
        session.appendFrame(doc.cropped(x: 0, y: 0, width: width, height: viewportH))
        session.appendFrame(doc.cropped(x: 0, y: 100, width: width, height: viewportH))

        guard let full = session.composeFinalImage() else {
            return XCTFail("Expected full stitched image")
        }
        XCTAssertEqual(full.height, 400)

        // trimTop + trimBottom == height -> nil
        XCTAssertNil(session.composeFinalImage(trimTopPixels: 200, trimBottomPixels: 200))
        XCTAssertNil(session.composeFinalImage(trimTopPixels: 400, trimBottomPixels: 0))
        XCTAssertNil(session.composeFinalImage(trimTopPixels: 0, trimBottomPixels: 400))

        // Leaving exactly 1 remaining row succeeds and matches that row pixel-for-pixel
        let singleRow = session.composeFinalImage(trimTopPixels: 150, trimBottomPixels: 249)
        XCTAssertEqual(singleRow?.height, 1)
        XCTAssertEqual(singleRow, full.cropped(x: 0, y: 150, width: width, height: 1))

        // Negative trims clamp safely to 0
        XCTAssertEqual(session.composeFinalImage(trimTopPixels: -10, trimBottomPixels: -25), full)
    }

    func testBackfillStripMemoryGuardrailRespected() {
        let width = 260
        let viewportH = 340
        let stickyTop = 40
        let trueStickyBottom = 30
        let activeH = viewportH - stickyTop - trueStickyBottom // 270
        let rowBytes = width * 4
        let workingBytes = (viewportH * rowBytes) + (width * viewportH)

        var baseCanvas = SyntheticCanvas(width: width, height: 900, fill: RGBA8Color(hex: 0xFFFFFF))
        let rich = makeRichDocument(width: width, height: 900, seedOffset: 97)
        baseCanvas.blit(from: rich, srcY: 0, dstY: 0, height: 900)
        // Blank 20 rows above true footer on frame 0 and frame 1 so frame 2 triggers a 20-row backfill
        baseCanvas.fillRect(x: 0, y: activeH - 20, w: width, h: 20, color: RGBA8Color(hex: 0xFFFFFF))
        baseCanvas.fillRect(x: 0, y: activeH + 60 - 20, w: width, h: 20, color: RGBA8Color(hex: 0xFFFFFF))
        let bodyDoc = baseCanvas.toPixelBuffer()

        let f0 = makeWebPageFrame(bodyDocument: bodyDoc, scrollOffsetY: 0, viewportHeight: viewportH, stickyTop: stickyTop, stickyBottom: trueStickyBottom, scrollbarWidth: 0, includeFloatingBadge: false)
        let f1 = makeWebPageFrame(bodyDocument: bodyDoc, scrollOffsetY: 60, viewportHeight: viewportH, stickyTop: stickyTop, stickyBottom: trueStickyBottom, scrollbarWidth: 0, includeFloatingBadge: false)
        let f2 = makeWebPageFrame(bodyDocument: bodyDoc, scrollOffsetY: 130, viewportHeight: viewportH, stickyTop: stickyTop, stickyBottom: trueStickyBottom, scrollbarWidth: 0, includeFloatingBadge: false)

        // Allow frame 0 + frame 1 (290 trimmed initial + 60 new = 350 rows) + 10 extra rows (< 20 backfill rows!)
        var config = ScrollCaptureConfig(maxHeightPixels: 10_000, maxFrames: 100)
        config.maxMemoryBytes = workingBytes + (360 * rowBytes)
        let session = ScrollStitchSession(config: config)

        session.appendFrame(f0)
        let p1 = session.appendFrame(f1)
        XCTAssertEqual(p1.lastDeltaY, 60)
        XCTAssertNil(p1.shouldStopReason)

        let p2 = session.appendFrame(f2)
        XCTAssertEqual(p2.shouldStopReason, .maxMemoryReached)
        XCTAssertLessThanOrEqual(p2.estimatedMemoryBytes, config.maxMemoryBytes)
        XCTAssertNotNil(session.composeFinalImage())
    }

    // MARK: - Native BGRA8, Monotonic Sticky, Temporal/Pyramid Aligner & Zero-Copy Precomputed Luma Tests

    private func convertRGBAToBGRA(_ rgba: PixelBuffer) -> PixelBuffer {
        precondition(rgba.format == .rgba8)
        let tightStride = rgba.width * 4
        var out = [UInt8](repeating: 0, count: tightStride * rgba.height)
        for y in 0..<rgba.height {
            let srcRow = y * rgba.bytesPerRow
            let dstRow = y * tightStride
            for x in 0..<rgba.width {
                let sOff = srcRow + x * 4
                let dOff = dstRow + x * 4
                out[dOff] = rgba.bytes[sOff + 2]     // B
                out[dOff + 1] = rgba.bytes[sOff + 1] // G
                out[dOff + 2] = rgba.bytes[sOff]     // R
                out[dOff + 3] = rgba.bytes[sOff + 3] // A
            }
        }
        return PixelBuffer(width: rgba.width, height: rgba.height, format: .bgra8, bytesPerRow: tightStride, bytes: out)
    }

    func testBGRA8PixelBufferOperationsAndStitchEquivalenceToRGBA8() {
        let width = 300
        let viewportH = 360
        let steps = [64, 92, 55, 118]
        let totalScroll = steps.reduce(0, +)
        let expectedH = viewportH + totalScroll
        let docRGBA = makeRichDocument(width: width, height: expectedH + 40, seedOffset: 103)
        let docBGRA = convertRGBAToBGRA(docRGBA)

        // 1. Verify rgba(atX:y:), luma(atX:y:), and toLuma8() match RGBA8 bit-for-bit.
        XCTAssertEqual(docBGRA.format, .bgra8)
        XCTAssertEqual(PixelFormat.bgra8.bytesPerPixel, 4)
        for y in stride(from: 0, to: 120, by: 7) {
            for x in stride(from: 0, to: width, by: 11) {
                XCTAssertEqual(docBGRA.rgba(atX: x, y: y), docRGBA.rgba(atX: x, y: y))
                XCTAssertEqual(docBGRA.luma(atX: x, y: y), docRGBA.luma(atX: x, y: y))
            }
        }
        XCTAssertEqual(docBGRA.toLuma8(), docRGBA.toLuma8())

        // 2. Verify padded-stride BGRA8, cropped, and downsampled preserve colors accurately.
        let sampleRGBA = docRGBA.cropped(x: 13, y: 21, width: 80, height: 60)
        let sampleBGRA = docBGRA.cropped(x: 13, y: 21, width: 80, height: 60)
        XCTAssertEqual(sampleBGRA.format, .bgra8)
        XCTAssertEqual(sampleBGRA, convertRGBAToBGRA(sampleRGBA))

        let paddedStride = 80 * 4 + 16
        var paddedBytes = [UInt8](repeating: 0xAA, count: paddedStride * 60)
        for row in 0..<60 {
            let srcOff = row * sampleBGRA.bytesPerRow
            let dstOff = row * paddedStride
            for b in 0..<(80 * 4) {
                paddedBytes[dstOff + b] = sampleBGRA.bytes[srcOff + b]
            }
        }
        let paddedBGRA = PixelBuffer(width: 80, height: 60, format: .bgra8, bytesPerRow: paddedStride, bytes: paddedBytes)
        XCTAssertEqual(paddedBGRA.toLuma8(), sampleRGBA.toLuma8())
        XCTAssertEqual(paddedBGRA.cropped(x: 5, y: 4, width: 32, height: 24).toLuma8(), sampleRGBA.cropped(x: 5, y: 4, width: 32, height: 24).toLuma8())

        let downRGBA = sampleRGBA.downsampled(maxWidth: 40)
        let downBGRA = sampleBGRA.downsampled(maxWidth: 40)
        XCTAssertEqual(downBGRA.format, .bgra8)
        XCTAssertEqual(downBGRA, convertRGBAToBGRA(downRGBA))

        let solidBGRA = PixelBuffer.solidBGRA(width: 12, height: 8, r: 240, g: 120, b: 10, a: 255)
        let expectedSolidLumaInt: Int = (77 * 240 + 150 * 120 + 29 * 10) >> 8
        let expectedSolidLuma = UInt8(expectedSolidLumaInt)
        XCTAssertEqual(solidBGRA.rgba(atX: 3, y: 4), RGBA8Color(r: 240, g: 120, b: 10, a: 255))
        XCTAssertEqual(solidBGRA.luma(atX: 3, y: 4), expectedSolidLuma)

        // 3. Verify ScrollStitchSession produces bit-equivalent output in .bgra8 vs .rgba8.
        let rgbaSession = ScrollStitchSession()
        let bgraSession = ScrollStitchSession()
        var offset = 0
        rgbaSession.appendFrame(docRGBA.cropped(x: 0, y: 0, width: width, height: viewportH))
        bgraSession.appendFrame(docBGRA.cropped(x: 0, y: 0, width: width, height: viewportH))

        for step in steps {
            offset += step
            let pRGBA = rgbaSession.appendFrame(docRGBA.cropped(x: 0, y: offset, width: width, height: viewportH))
            let pBGRA = bgraSession.appendFrame(docBGRA.cropped(x: 0, y: offset, width: width, height: viewportH))
            XCTAssertEqual(pBGRA.lastDeltaY, pRGBA.lastDeltaY)
            XCTAssertEqual(pBGRA.lastDeltaY, step)
        }

        guard let stitchedRGBA = rgbaSession.composeFinalImage(),
              let stitchedBGRA = bgraSession.composeFinalImage() else {
            return XCTFail("Expected both RGBA8 and BGRA8 stitched images")
        }
        XCTAssertEqual(stitchedBGRA.format, .bgra8)
        XCTAssertEqual(stitchedBGRA, convertRGBAToBGRA(stitchedRGBA))

        // 4. Verify composeFinalBytes matches composeFinalImage byte-for-byte.
        guard let layout = bgraSession.finalImageLayout() else {
            return XCTFail("Expected final image layout")
        }
        XCTAssertEqual(layout.format, .bgra8)
        XCTAssertEqual(layout.totalBytes, stitchedBGRA.byteCount)
        var rawOut = [UInt8](repeating: 0, count: layout.totalBytes)
        let composedLayout = rawOut.withUnsafeMutableBufferPointer { buf -> StitchedImageLayout? in
            guard let ptr = buf.baseAddress else { return nil }
            return bgraSession.composeFinalBytes(into: ptr, byteCount: layout.totalBytes)
        }
        XCTAssertEqual(composedLayout, layout)
        XCTAssertEqual(rawOut, stitchedBGRA.bytes)
    }

    func testStickyBandDetectorPriorBandsMatchesFullScanAcrossEdgeCases() {
        let detector = StickyBandDetector()

        // 1. Standard webpage with sticky header, footer, and right scrollbar (exact & over-estimated priors).
        let body = makeRichDocument(width: 320, height: 1_000, seedOffset: 109)
        let f0 = makeWebPageFrame(bodyDocument: body, scrollOffsetY: 0, viewportHeight: 400, stickyTop: 60, stickyBottom: 40, scrollbarWidth: 12)
        let f1 = makeWebPageFrame(bodyDocument: body, scrollOffsetY: 85, viewportHeight: 400, stickyTop: 60, stickyBottom: 40, scrollbarWidth: 12)

        let fullAnalysis = detector.analyze(previous: f0, current: f1)
        let exactPrior = detector.analyze(previous: f0, current: f1, priorBands: fullAnalysis.bands)
        XCTAssertFalse(exactPrior.isIdenticalFrame)
        XCTAssertEqual(exactPrior.bands, fullAnalysis.bands)

        let oversizedPrior = StickyBands(topHeight: 110, bottomHeight: 90, rightScrollbarWidth: 24)
        let shrunkPrior = detector.analyze(previous: f0, current: f1, priorBands: oversizedPrior)
        XCTAssertFalse(shrunkPrior.isIdenticalFrame)
        XCTAssertEqual(shrunkPrior.bands, fullAnalysis.bands)

        // 2. Locked-zero fast path: returns .zero on scrolling frame and isIdenticalFrame on identical/cursor frames.
        let zeroPriorScroll = detector.analyze(previous: f0, current: f1, priorBands: .zero)
        XCTAssertFalse(zeroPriorScroll.isIdenticalFrame)
        XCTAssertEqual(zeroPriorScroll.bands, .zero)

        let zeroPriorIdentical = detector.analyze(previous: f0, current: f0, priorBands: .zero)
        XCTAssertTrue(zeroPriorIdentical.isIdenticalFrame)
        XCTAssertEqual(zeroPriorIdentical.bands, .zero)

        let ideDoc = makeIDEDocument(width: 360, height: 600)
        let ideBase = ideDoc.cropped(x: 0, y: 0, width: 360, height: 396)
        let ideCursor = overlayBlinkingCursor(on: ideBase)
        let priorBlink = detector.analyze(previous: ideBase, current: ideCursor, priorBands: .zero)
        XCTAssertTrue(priorBlink.isIdenticalFrame)
        XCTAssertEqual(priorBlink.bands, .zero)

        // 3. Moving scrollbar thumb: prior with scrollbarWidth=12 shrinks cleanly while keeping header & footer intact.
        var moving0 = SyntheticCanvas(width: 320, height: 400)
        moving0.bytes = makeWebPageFrame(bodyDocument: body, scrollOffsetY: 0, viewportHeight: 400, stickyTop: 60, stickyBottom: 40, scrollbarWidth: 0, includeFloatingBadge: false).bytes
        moving0.fillRect(x: 308, y: 60, w: 12, h: 300, color: RGBA8Color(hex: 0xE2E8F0))
        moving0.fillRect(x: 310, y: 68, w: 8, h: 52, color: RGBA8Color(hex: 0x64748B))

        var moving1 = SyntheticCanvas(width: 320, height: 400)
        moving1.bytes = makeWebPageFrame(bodyDocument: body, scrollOffsetY: 90, viewportHeight: 400, stickyTop: 60, stickyBottom: 40, scrollbarWidth: 0, includeFloatingBadge: false).bytes
        moving1.fillRect(x: 308, y: 60, w: 12, h: 300, color: RGBA8Color(hex: 0xE2E8F0))
        moving1.fillRect(x: 310, y: 170, w: 8, h: 52, color: RGBA8Color(hex: 0x64748B))

        let movingFull = detector.analyze(previous: moving0.toPixelBuffer(), current: moving1.toPixelBuffer())
        let movingPrior = detector.analyze(
            previous: moving0.toPixelBuffer(),
            current: moving1.toPixelBuffer(),
            priorBands: StickyBands(topHeight: 60, bottomHeight: 40, rightScrollbarWidth: 12)
        )
        XCTAssertEqual(movingPrior.bands, movingFull.bands)
        XCTAssertEqual(movingPrior.bands.topHeight, 60)
        XCTAssertEqual(movingPrior.bands.bottomHeight, 40)

        // 4. Dark noisy table header (±2 frame-to-frame luma jitter).
        let darkBody = makeIDEDocument(width: 340, height: 700, lineHeight: 22)
        func makeNoisyDarkFrame(offsetY: Int, seed: Int) -> PixelBuffer {
            var c = SyntheticCanvas(width: 340, height: 380, fill: RGBA8Color(hex: 0x161B22))
            c.blit(from: darkBody, srcY: offsetY, dstY: 48, height: 332)
            c.fillRect(x: 0, y: 0, w: 340, h: 48, color: RGBA8Color(hex: 0x0D1117))
            c.fillRect(x: 16, y: 16, w: 72, h: 12, color: RGBA8Color(hex: 0x58A6FF))
            c.fillRect(x: 0, y: 47, w: 340, h: 1, color: RGBA8Color(hex: 0x30363D))
            for row in 0..<380 {
                let rowOff = row * 340 * 4
                for col in 0..<340 {
                    let jitter = Int(deterministicHash(row * 131 + col * 17 + seed * 997) % 3) - 1
                    let o = rowOff + col * 4
                    c.bytes[o] = UInt8(clamping: Int(c.bytes[o]) + jitter)
                    c.bytes[o + 1] = UInt8(clamping: Int(c.bytes[o + 1]) + jitter)
                    c.bytes[o + 2] = UInt8(clamping: Int(c.bytes[o + 2]) + jitter)
                }
            }
            return c.toPixelBuffer()
        }
        let d0 = makeNoisyDarkFrame(offsetY: 0, seed: 11)
        let d1 = makeNoisyDarkFrame(offsetY: 72, seed: 12)
        let darkFull = detector.analyze(previous: d0, current: d1)
        let darkPrior = detector.analyze(previous: d0, current: d1, priorBands: darkFull.bands)
        XCTAssertFalse(darkPrior.isIdenticalFrame)
        XCTAssertEqual(darkPrior.bands, darkFull.bands)
        XCTAssertGreaterThanOrEqual(darkPrior.bands.topHeight, 46)
        XCTAssertLessThanOrEqual(darkPrior.bands.topHeight, 50)
    }

    func testStripAlignerCachedProfileAndTemporalPriorMatchesUncachedAcrossScenarios() {
        let aligner = StripAligner()

        // 1. Tall viewport (1200px -> exercises 4x vertical pyramid) with steady scroll, ±1px jitter, and abrupt 520px jump.
        let tallDoc = makeRichDocument(width: 360, height: 2_600, seedOffset: 127)
        let viewportH = 1_200
        let offsets = [0, 140, 280, 421, 941, 1_121] // steady 140 -> 140 -> 141 (+1 jitter) -> 520 jump -> 180
        let expectedDeltas = [140, 140, 141, 520, 180]

        var cachedProfile: StripAligner.FrameProfileCache?
        var prevDelta: Int?
        for i in 0..<expectedDeltas.count {
            let prev = tallDoc.cropped(x: 0, y: offsets[i], width: 360, height: viewportH)
            let curr = tallDoc.cropped(x: 0, y: offsets[i + 1], width: 360, height: viewportH)

            let uncached = aligner.align(previous: prev, current: curr)
            let (optimized, nextProfile) = aligner.align(
                previous: prev,
                current: curr,
                stickyBands: .zero,
                predictedDeltaY: prevDelta,
                cachedPreviousProfile: cachedProfile
            )

            XCTAssertEqual(uncached.deltaY, expectedDeltas[i], "Uncached failed at step \(i)")
            XCTAssertEqual(optimized.deltaY, expectedDeltas[i], "Optimized failed at step \(i)")
            XCTAssertGreaterThanOrEqual(optimized.confidence, 0.95)
            prevDelta = optimized.deltaY
            cachedProfile = nextProfile
        }

        // 2. IDE blinking cursor with temporal prior + cached profile.
        let ideDoc = makeIDEDocument(width: 360, height: 900, lineHeight: 22)
        let ide0 = overlayBlinkingCursor(on: ideDoc.cropped(x: 0, y: 0, width: 360, height: 396))
        let ide1 = ideDoc.cropped(x: 0, y: 66, width: 360, height: 396)
        let ide2 = overlayBlinkingCursor(on: ideDoc.cropped(x: 0, y: 132, width: 360, height: 396))

        let (ideRes1, ideProf1) = aligner.align(previous: ide0, current: ide1, predictedDeltaY: nil, cachedPreviousProfile: nil)
        XCTAssertEqual(ideRes1.deltaY, 66)
        let (ideRes2, _) = aligner.align(previous: ide1, current: ide2, predictedDeltaY: 66, cachedPreviousProfile: ideProf1)
        let ideRes2Uncached = aligner.align(previous: ide1, current: ide2)
        XCTAssertEqual(ideRes2.deltaY, 66)
        XCTAssertEqual(ideRes2.deltaY, ideRes2Uncached.deltaY)
        XCTAssertGreaterThanOrEqual(ideRes2.confidence, 0.95)

        // 3. Corner FAB + sticky header/footer/scrollbar with cached profile & temporal prior.
        let webBody = makeRichDocument(width: 320, height: 1_200, seedOffset: 137)
        let bands = StickyBands(topHeight: 60, bottomHeight: 40, rightScrollbarWidth: 12)
        let w0 = makeWebPageFrame(bodyDocument: webBody, scrollOffsetY: 0, viewportHeight: 400, includeFloatingBadge: true)
        let w1 = makeWebPageFrame(bodyDocument: webBody, scrollOffsetY: 84, viewportHeight: 400, includeFloatingBadge: true)
        let w2 = makeWebPageFrame(bodyDocument: webBody, scrollOffsetY: 168, viewportHeight: 400, includeFloatingBadge: true)

        let (wRes1, wProf1) = aligner.align(previous: w0, current: w1, stickyBands: bands, predictedDeltaY: nil, cachedPreviousProfile: nil)
        XCTAssertEqual(wRes1.deltaY, 84)
        XCTAssertNotNil(wProf1)
        let (wRes2, _) = aligner.align(previous: w1, current: w2, stickyBands: bands, predictedDeltaY: 84, cachedPreviousProfile: wProf1)
        let wRes2Uncached = aligner.align(previous: w1, current: w2, stickyBands: bands)
        XCTAssertEqual(wRes2.deltaY, 84)
        XCTAssertEqual(wRes2.deltaY, wRes2Uncached.deltaY)
        XCTAssertGreaterThanOrEqual(wRes2.confidence, 0.90)
    }

    func testAppendFrameWithPrecomputedLumaMatchesAppendFrameAndSkipsCopiesOnDuplicates() {
        // Part A: Plain BGRA8 scrolling with duplicate bursts and a glitch frame (0 extractStripRows on duplicates/glitches).
        let width = 300
        let viewportH = 360
        let steps = [72, 72, 108, 49]
        let totalScroll = steps.reduce(0, +)
        let docRGBA = makeRichDocument(width: width, height: viewportH + totalScroll + 60, seedOffset: 149)
        let docBGRA = convertRGBAToBGRA(docRGBA)
        let glitchBGRA = convertRGBAToBGRA(makeRichDocument(width: width, height: viewportH, seedOffset: 999))

        let baselineSession = ScrollStitchSession()
        let zeroCopySession = ScrollStitchSession()

        var fullExtractCalls = 0
        var stripExtractCalls = 0
        var extractedTotalRows = 0

        func feedZeroCopy(_ frame: PixelBuffer) -> ScrollStitchProgress {
            let luma = frame.toLuma8()
            return zeroCopySession.appendFrameWithPrecomputedLuma(
                luma: luma,
                format: .bgra8,
                ignoreBottomOut: true,
                extractStripRows: { startY, height in
                    stripExtractCalls += 1
                    extractedTotalRows += height
                    return frame.cropped(x: 0, y: startY, width: frame.width, height: height)
                },
                extractFullFrame: {
                    fullExtractCalls += 1
                    return frame
                }
            )
        }

        let f0 = docBGRA.cropped(x: 0, y: 0, width: width, height: viewportH)
        baselineSession.appendFrame(f0, ignoreBottomOut: true)
        let p0 = feedZeroCopy(f0)
        XCTAssertEqual(p0.frameCount, 1)
        XCTAssertEqual(fullExtractCalls, 1)
        XCTAssertEqual(stripExtractCalls, 0)

        var offset = 0
        for (idx, step) in steps.enumerated() {
            // Inject 3 stationary duplicates before each scroll — must invoke extractStripRows ZERO times!
            let dupFrame = docBGRA.cropped(x: 0, y: offset, width: width, height: viewportH)
            let callsBeforeDups = stripExtractCalls
            for _ in 0..<3 {
                baselineSession.appendFrame(dupFrame, ignoreBottomOut: true)
                let pDup = feedZeroCopy(dupFrame)
                XCTAssertEqual(pDup.lastDeltaY, 0)
            }
            XCTAssertEqual(stripExtractCalls, callsBeforeDups, "Duplicate frames must never call extractStripRows")

            // Inject an unrelated glitch frame mid-session — must also invoke extractStripRows ZERO times!
            if idx == 1 {
                baselineSession.appendFrame(glitchBGRA, ignoreBottomOut: true)
                let pGlitch = feedZeroCopy(glitchBGRA)
                XCTAssertTrue(pGlitch.lowConfidenceWarning)
                XCTAssertEqual(stripExtractCalls, callsBeforeDups, "Rejected frames must never call extractStripRows")
            }

            offset += step
            let nextFrame = docBGRA.cropped(x: 0, y: offset, width: width, height: viewportH)
            let pBase = baselineSession.appendFrame(nextFrame, ignoreBottomOut: true)
            let pZero = feedZeroCopy(nextFrame)
            XCTAssertEqual(pZero.lastDeltaY, pBase.lastDeltaY)
            XCTAssertEqual(pZero.lastDeltaY, step)
            XCTAssertFalse(pZero.lowConfidenceWarning)
        }

        XCTAssertEqual(fullExtractCalls, 1)
        XCTAssertEqual(stripExtractCalls, steps.count)
        XCTAssertEqual(extractedTotalRows, totalScroll)
        XCTAssertEqual(zeroCopySession.composeFinalImage(), baselineSession.composeFinalImage())
        XCTAssertEqual(
            zeroCopySession.buildPreviewThumbnail(maxWidth: 160, maxTailHeight: 500),
            baselineSession.buildPreviewThumbnail(maxWidth: 160, maxTailHeight: 500)
        )

        // Part B: Webpage with sticky header + shrinking sticky footer backfill + corner FAB in BGRA8.
        let webW = 300
        let webVH = 380
        let stickyTop = 50
        let trueStickyBottom = 40
        let activeH = webVH - stickyTop - trueStickyBottom
        var baseCanvas = SyntheticCanvas(width: webW, height: 900, fill: RGBA8Color(hex: 0xFFFFFF))
        let rich = makeRichDocument(width: webW, height: 900, seedOffset: 157)
        baseCanvas.blit(from: rich, srcY: 0, dstY: 0, height: 900)
        baseCanvas.fillRect(x: 0, y: activeH - 18, w: webW, h: 18, color: RGBA8Color(hex: 0xFFFFFF))
        baseCanvas.fillRect(x: 0, y: activeH + 80 - 18, w: webW, h: 18, color: RGBA8Color(hex: 0xFFFFFF))
        let bodyDoc = baseCanvas.toPixelBuffer()

        let webFrames = [0, 80, 170, 250].map { scrollY in
            convertRGBAToBGRA(
                makeWebPageFrame(
                    bodyDocument: bodyDoc,
                    scrollOffsetY: scrollY,
                    viewportHeight: webVH,
                    stickyTop: stickyTop,
                    stickyBottom: trueStickyBottom,
                    scrollbarWidth: 12,
                    includeFloatingBadge: true
                )
            )
        }

        let webBaseline = ScrollStitchSession()
        let webZeroCopy = ScrollStitchSession()
        var webFullCalls = 0
        var webStripCalls = 0

        for frame in webFrames {
            let pBase = webBaseline.appendFrame(frame, ignoreBottomOut: true)
            let pZero = webZeroCopy.appendFrameWithPrecomputedLuma(
                luma: frame.toLuma8(),
                format: .bgra8,
                ignoreBottomOut: true,
                extractStripRows: { startY, height in
                    webStripCalls += 1
                    return frame.cropped(x: 0, y: startY, width: frame.width, height: height)
                },
                extractFullFrame: {
                    webFullCalls += 1
                    return frame
                }
            )
            XCTAssertEqual(pZero.lastDeltaY, pBase.lastDeltaY)
            XCTAssertEqual(pZero.detectedStickyTop, pBase.detectedStickyTop)
            XCTAssertEqual(pZero.detectedStickyBottom, pBase.detectedStickyBottom)
            XCTAssertEqual(pZero.totalHeightPixels, pBase.totalHeightPixels)

            // Stationary duplicate between frames must never trigger strip extraction.
            let callsSnapshot = webStripCalls
            _ = webZeroCopy.appendFrameWithPrecomputedLuma(
                luma: frame.toLuma8(),
                format: .bgra8,
                ignoreBottomOut: true,
                extractStripRows: { startY, height in
                    webStripCalls += 1
                    return frame.cropped(x: 0, y: startY, width: frame.width, height: height)
                },
                extractFullFrame: {
                    webFullCalls += 1
                    return frame
                }
            )
            XCTAssertEqual(webStripCalls, callsSnapshot)
        }

        XCTAssertEqual(webFullCalls, 1)
        XCTAssertEqual(webZeroCopy.composeFinalImage(), webBaseline.composeFinalImage())
        XCTAssertEqual(
            webZeroCopy.buildPreviewThumbnail(maxWidth: 180, maxTailHeight: 450),
            webBaseline.buildPreviewThumbnail(maxWidth: 180, maxTailHeight: 450)
        )
    }
}
