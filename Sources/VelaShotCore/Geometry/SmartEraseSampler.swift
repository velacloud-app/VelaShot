import Foundation

/// Pure-Swift local border sampling and inverse-distance weighted background reconstruction for Smart Erase.
/// Reconstructs solid and linear-gradient UI backgrounds without any bundled ML models.
public enum SmartEraseSampler {
    private struct SampleRGBA {
        var r: Double
        var g: Double
        var b: Double
        var a: Double
    }

    /// Erases pixels inside `rect` by sampling a thin border ring just outside `rect` and filling interior pixels
    /// via inverse-distance weighted interpolation from the nearest valid top/bottom/left/right border samples.
    public static func erase(
        in buffer: PixelBuffer,
        rect: PixelRect,
        borderSampleThickness: Int = 3
    ) -> PixelBuffer {
        guard !buffer.isEmpty else { return buffer }

        let clamped = rect.clamped(toWidth: buffer.width, height: buffer.height)
        guard !clamped.isEmpty else { return buffer }

        let x0 = clamped.minX
        let x1 = clamped.maxX
        let y0 = clamped.minY
        let y1 = clamped.maxY
        let rectW = x1 - x0
        let rectH = y1 - y0
        let thickness = max(1, borderSampleThickness)

        let hasTop = y0 > 0
        let hasBottom = y1 < buffer.height
        let hasLeft = x0 > 0
        let hasRight = x1 < buffer.width

        // If the target covers the entire image, there is no outside border to sample.
        guard hasTop || hasBottom || hasLeft || hasRight else {
            return buffer
        }

        let topStartY = max(0, y0 - thickness)
        let topEndY = y0
        let topCenterY = Double(topStartY + topEndY - 1) * 0.5

        let bottomStartY = y1
        let bottomEndY = min(buffer.height, y1 + thickness)
        let bottomCenterY = Double(bottomStartY + bottomEndY - 1) * 0.5

        let leftStartX = max(0, x0 - thickness)
        let leftEndX = x0
        let leftCenterX = Double(leftStartX + leftEndX - 1) * 0.5

        let rightStartX = x1
        let rightEndX = min(buffer.width, x1 + thickness)
        let rightCenterX = Double(rightStartX + rightEndX - 1) * 0.5

        var topSamples = [SampleRGBA](repeating: SampleRGBA(r: 0, g: 0, b: 0, a: 255), count: hasTop ? rectW : 0)
        if hasTop {
            let count = Double(topEndY - topStartY)
            for col in 0..<rectW {
                let px = x0 + col
                var sr = 0.0, sg = 0.0, sb = 0.0, sa = 0.0
                for py in topStartY..<topEndY {
                    let c = buffer.rgba(atX: px, y: py)
                    sr += Double(c.r)
                    sg += Double(c.g)
                    sb += Double(c.b)
                    sa += Double(c.a)
                }
                topSamples[col] = SampleRGBA(r: sr / count, g: sg / count, b: sb / count, a: sa / count)
            }
        }

        var bottomSamples = [SampleRGBA](repeating: SampleRGBA(r: 0, g: 0, b: 0, a: 255), count: hasBottom ? rectW : 0)
        if hasBottom {
            let count = Double(bottomEndY - bottomStartY)
            for col in 0..<rectW {
                let px = x0 + col
                var sr = 0.0, sg = 0.0, sb = 0.0, sa = 0.0
                for py in bottomStartY..<bottomEndY {
                    let c = buffer.rgba(atX: px, y: py)
                    sr += Double(c.r)
                    sg += Double(c.g)
                    sb += Double(c.b)
                    sa += Double(c.a)
                }
                bottomSamples[col] = SampleRGBA(r: sr / count, g: sg / count, b: sb / count, a: sa / count)
            }
        }

        var leftSamples = [SampleRGBA](repeating: SampleRGBA(r: 0, g: 0, b: 0, a: 255), count: hasLeft ? rectH : 0)
        if hasLeft {
            let count = Double(leftEndX - leftStartX)
            for row in 0..<rectH {
                let py = y0 + row
                var sr = 0.0, sg = 0.0, sb = 0.0, sa = 0.0
                for px in leftStartX..<leftEndX {
                    let c = buffer.rgba(atX: px, y: py)
                    sr += Double(c.r)
                    sg += Double(c.g)
                    sb += Double(c.b)
                    sa += Double(c.a)
                }
                leftSamples[row] = SampleRGBA(r: sr / count, g: sg / count, b: sb / count, a: sa / count)
            }
        }

        var rightSamples = [SampleRGBA](repeating: SampleRGBA(r: 0, g: 0, b: 0, a: 255), count: hasRight ? rectH : 0)
        if hasRight {
            let count = Double(rightEndX - rightStartX)
            for row in 0..<rectH {
                let py = y0 + row
                var sr = 0.0, sg = 0.0, sb = 0.0, sa = 0.0
                for px in rightStartX..<rightEndX {
                    let c = buffer.rgba(atX: px, y: py)
                    sr += Double(c.r)
                    sg += Double(c.g)
                    sb += Double(c.b)
                    sa += Double(c.a)
                }
                rightSamples[row] = SampleRGBA(r: sr / count, g: sg / count, b: sb / count, a: sa / count)
            }
        }

        var leftWeights = [Double](repeating: 0.0, count: hasLeft ? rectW : 0)
        if hasLeft {
            for col in 0..<rectW {
                leftWeights[col] = 1.0 / max(1.0, Double(x0 + col) - leftCenterX)
            }
        }

        var rightWeights = [Double](repeating: 0.0, count: hasRight ? rectW : 0)
        if hasRight {
            for col in 0..<rectW {
                rightWeights[col] = 1.0 / max(1.0, rightCenterX - Double(x0 + col))
            }
        }

        var outBytes = buffer.bytes
        let stride = buffer.bytesPerRow
        let format = buffer.format

        outBytes.withUnsafeMutableBufferPointer { outBuf in
            guard let outBase = outBuf.baseAddress else { return }
            topSamples.withUnsafeBufferPointer { topBuf in
                bottomSamples.withUnsafeBufferPointer { bottomBuf in
                    leftSamples.withUnsafeBufferPointer { leftBuf in
                        rightSamples.withUnsafeBufferPointer { rightBuf in
                            leftWeights.withUnsafeBufferPointer { leftWBuf in
                                rightWeights.withUnsafeBufferPointer { rightWBuf in
                                    let topPtr = topBuf.baseAddress
                                    let bottomPtr = bottomBuf.baseAddress
                                    let leftPtr = leftBuf.baseAddress
                                    let rightPtr = rightBuf.baseAddress
                                    let leftWPtr = leftWBuf.baseAddress
                                    let rightWPtr = rightWBuf.baseAddress

                                    for row in 0..<rectH {
                                        let py = y0 + row
                                        let pyD = Double(py)
                                        let wTop = hasTop ? 1.0 / max(1.0, pyD - topCenterY) : 0.0
                                        let wBottom = hasBottom ? 1.0 / max(1.0, bottomCenterY - pyD) : 0.0
                                        let leftSample = hasLeft ? leftPtr![row] : SampleRGBA(r: 0, g: 0, b: 0, a: 0)
                                        let rightSample = hasRight ? rightPtr![row] : SampleRGBA(r: 0, g: 0, b: 0, a: 0)
                                        let rowBase = outBase.advanced(by: py * stride)

                                        switch format {
                                        case .rgba8, .bgra8:
                                            let isBGRA = (format == .bgra8)
                                            var col = 0
                                            var dstOff = x0 * 4
                                            while col < rectW {
                                                var wr = 0.0
                                                var wg = 0.0
                                                var wb = 0.0
                                                var wa = 0.0
                                                var wSum = 0.0

                                                if hasTop {
                                                    let s = topPtr![col]
                                                    wr += s.r * wTop
                                                    wg += s.g * wTop
                                                    wb += s.b * wTop
                                                    wa += s.a * wTop
                                                    wSum += wTop
                                                }
                                                if hasBottom {
                                                    let s = bottomPtr![col]
                                                    wr += s.r * wBottom
                                                    wg += s.g * wBottom
                                                    wb += s.b * wBottom
                                                    wa += s.a * wBottom
                                                    wSum += wBottom
                                                }
                                                if hasLeft {
                                                    let wLeft = leftWPtr![col]
                                                    wr += leftSample.r * wLeft
                                                    wg += leftSample.g * wLeft
                                                    wb += leftSample.b * wLeft
                                                    wa += leftSample.a * wLeft
                                                    wSum += wLeft
                                                }
                                                if hasRight {
                                                    let wRight = rightWPtr![col]
                                                    wr += rightSample.r * wRight
                                                    wg += rightSample.g * wRight
                                                    wb += rightSample.b * wRight
                                                    wa += rightSample.a * wRight
                                                    wSum += wRight
                                                }

                                                if wSum > 0 {
                                                    let invW = 1.0 / wSum
                                                    let outR = UInt8(clamping: Int((wr * invW).rounded()))
                                                    let outG = UInt8(clamping: Int((wg * invW).rounded()))
                                                    let outB = UInt8(clamping: Int((wb * invW).rounded()))
                                                    let outA = UInt8(clamping: Int((wa * invW).rounded()))
                                                    if isBGRA {
                                                        rowBase[dstOff] = outB
                                                        rowBase[dstOff + 1] = outG
                                                        rowBase[dstOff + 2] = outR
                                                        rowBase[dstOff + 3] = outA
                                                    } else {
                                                        rowBase[dstOff] = outR
                                                        rowBase[dstOff + 1] = outG
                                                        rowBase[dstOff + 2] = outB
                                                        rowBase[dstOff + 3] = outA
                                                    }
                                                }
                                                col += 1
                                                dstOff += 4
                                            }

                                        case .luma8:
                                            var col = 0
                                            while col < rectW {
                                                var wr = 0.0
                                                var wSum = 0.0

                                                if hasTop {
                                                    wr += topPtr![col].r * wTop
                                                    wSum += wTop
                                                }
                                                if hasBottom {
                                                    wr += bottomPtr![col].r * wBottom
                                                    wSum += wBottom
                                                }
                                                if hasLeft {
                                                    let wLeft = leftWPtr![col]
                                                    wr += leftSample.r * wLeft
                                                    wSum += wLeft
                                                }
                                                if hasRight {
                                                    let wRight = rightWPtr![col]
                                                    wr += rightSample.r * wRight
                                                    wSum += wRight
                                                }

                                                if wSum > 0 {
                                                    rowBase[x0 + col] = UInt8(clamping: Int((wr / wSum).rounded()))
                                                }
                                                col += 1
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        return PixelBuffer(
            width: buffer.width,
            height: buffer.height,
            format: buffer.format,
            bytesPerRow: buffer.bytesPerRow,
            bytes: outBytes
        )
    }
}
