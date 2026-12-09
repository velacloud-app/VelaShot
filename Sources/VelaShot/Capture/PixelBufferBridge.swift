import Accelerate
import AppKit
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import VelaShotCore

/// Bridges CoreGraphics / CoreVideo image surfaces with VelaShotCore's pure-Foundation `PixelBuffer`.
public enum PixelBufferBridge {
    private static let sharedCIContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])

    /// Renders a `CGImage` into a tight-stride sRGB RGBA8 (`premultipliedLast`) `PixelBuffer`.
    public static func makePixelBuffer(from cgImage: CGImage) -> PixelBuffer? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !totalOverflow, totalBytes > 0 else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        var rendered = false
        let bytes = [UInt8](unsafeUninitializedCapacity: totalBytes) { buffer, initializedCount in
            guard let baseAddress = buffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                initializedCount = 0
                return
            }

            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            initializedCount = totalBytes
            rendered = true
        }

        guard rendered else { return nil }
        return PixelBuffer(
            width: width,
            height: height,
            format: .rgba8,
            bytesPerRow: bytesPerRow,
            bytes: bytes
        )
    }

    /// Converts a `CVPixelBuffer` (fast-path SIMD BGRA32 -> RGBA8 with optional pixel crop) into a tight `PixelBuffer`.
    public static func makePixelBuffer(
        from cvPixelBuffer: CVPixelBuffer,
        cropPixelRect: CGRect? = nil
    ) -> PixelBuffer? {
        let srcWidth = CVPixelBufferGetWidth(cvPixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(cvPixelBuffer)
        guard srcWidth > 0, srcHeight > 0 else { return nil }

        let cropX: Int
        let cropY: Int
        let cropW: Int
        let cropH: Int

        if let crop = cropPixelRect {
            let std = crop.standardized
            let clampedX = max(0, min(srcWidth, Int(std.origin.x.rounded())))
            let clampedY = max(0, min(srcHeight, Int(std.origin.y.rounded())))
            let clampedW = max(0, min(srcWidth - clampedX, Int(std.width.rounded())))
            let clampedH = max(0, min(srcHeight - clampedY, Int(std.height.rounded())))
            cropX = clampedX
            cropY = clampedY
            cropW = clampedW
            cropH = clampedH
        } else {
            cropX = 0
            cropY = 0
            cropW = srcWidth
            cropH = srcHeight
        }

        guard cropW > 0, cropH > 0 else { return nil }

        let pixelFormat = CVPixelBufferGetPixelFormatType(cvPixelBuffer)

        if pixelFormat == kCVPixelFormatType_32BGRA ||
            pixelFormat == kCVPixelFormatType_32RGBA ||
            pixelFormat == kCVPixelFormatType_32ARGB {
            let lockStatus = CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly)
            guard lockStatus == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly) }

            guard let baseAddress = CVPixelBufferGetBaseAddress(cvPixelBuffer) else {
                return nil
            }

            let srcBytesPerRow = CVPixelBufferGetBytesPerRow(cvPixelBuffer)
            guard srcBytesPerRow >= (cropX + cropW) * 4 else {
                return nil
            }

            let (dstBytesPerRow, rowOverflow) = cropW.multipliedReportingOverflow(by: 4)
            let (totalBytes, totalOverflow) = dstBytesPerRow.multipliedReportingOverflow(by: cropH)
            guard !rowOverflow, !totalOverflow, totalBytes > 0 else { return nil }

            let srcOffset = cropY * srcBytesPerRow + cropX * 4
            let srcStart = baseAddress.advanced(by: srcOffset)

            var converted = false
            let out = [UInt8](unsafeUninitializedCapacity: totalBytes) { dstBuffer, initializedCount in
                guard let dstBytes = dstBuffer.baseAddress else {
                    initializedCount = 0
                    return
                }
                let dstBase = UnsafeMutableRawPointer(dstBytes)

                switch pixelFormat {
                case kCVPixelFormatType_32RGBA:
                    if srcBytesPerRow == dstBytesPerRow && cropX == 0 {
                        memcpy(dstBase, srcStart, totalBytes)
                    } else {
                        for row in 0..<cropH {
                            let sPtr = srcStart.advanced(by: row * srcBytesPerRow)
                            let dPtr = dstBase.advanced(by: row * dstBytesPerRow)
                            memcpy(dPtr, sPtr, dstBytesPerRow)
                        }
                    }
                    initializedCount = totalBytes
                    converted = true

                case kCVPixelFormatType_32BGRA:
                    var srcVImage = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcStart),
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: srcBytesPerRow
                    )
                    var dstVImage = vImage_Buffer(
                        data: dstBase,
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: dstBytesPerRow
                    )
                    // BGRA [0:B, 1:G, 2:R, 3:A] -> RGBA [2:R, 1:G, 0:B, 3:A]
                    let permuteMap: [UInt8] = [2, 1, 0, 3]
                    let err = vImagePermuteChannels_ARGB8888(
                        &srcVImage,
                        &dstVImage,
                        permuteMap,
                        vImage_Flags(kvImageNoFlags)
                    )
                    if err != kvImageNoError {
                        let srcBytes = srcStart.assumingMemoryBound(to: UInt8.self)
                        for row in 0..<cropH {
                            let sRow = row * srcBytesPerRow
                            let dRow = row * dstBytesPerRow
                            var x = 0
                            while x < dstBytesPerRow {
                                dstBytes[dRow + x] = srcBytes[sRow + x + 2]
                                dstBytes[dRow + x + 1] = srcBytes[sRow + x + 1]
                                dstBytes[dRow + x + 2] = srcBytes[sRow + x]
                                dstBytes[dRow + x + 3] = srcBytes[sRow + x + 3]
                                x += 4
                            }
                        }
                    }
                    initializedCount = totalBytes
                    converted = true

                case kCVPixelFormatType_32ARGB:
                    var srcVImage = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcStart),
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: srcBytesPerRow
                    )
                    var dstVImage = vImage_Buffer(
                        data: dstBase,
                        height: vImagePixelCount(cropH),
                        width: vImagePixelCount(cropW),
                        rowBytes: dstBytesPerRow
                    )
                    // ARGB [0:A, 1:R, 2:G, 3:B] -> RGBA [1:R, 2:G, 3:B, 0:A]
                    let permuteMap: [UInt8] = [1, 2, 3, 0]
                    let err = vImagePermuteChannels_ARGB8888(
                        &srcVImage,
                        &dstVImage,
                        permuteMap,
                        vImage_Flags(kvImageNoFlags)
                    )
                    if err != kvImageNoError {
                        let srcBytes = srcStart.assumingMemoryBound(to: UInt8.self)
                        for row in 0..<cropH {
                            let sRow = row * srcBytesPerRow
                            let dRow = row * dstBytesPerRow
                            var x = 0
                            while x < dstBytesPerRow {
                                dstBytes[dRow + x] = srcBytes[sRow + x + 1]
                                dstBytes[dRow + x + 1] = srcBytes[sRow + x + 2]
                                dstBytes[dRow + x + 2] = srcBytes[sRow + x + 3]
                                dstBytes[dRow + x + 3] = srcBytes[sRow + x]
                                x += 4
                            }
                        }
                    }
                    initializedCount = totalBytes
                    converted = true

                default:
                    initializedCount = 0
                }
            }

            guard converted else { return nil }
            return PixelBuffer(
                width: cropW,
                height: cropH,
                format: .rgba8,
                bytesPerRow: dstBytesPerRow,
                bytes: out
            )
        }

        // Fallback path for non-32-bit packed formats (e.g. YCbCr 420v/420f or 10-bit surfaces).
        let ciImage = CIImage(cvPixelBuffer: cvPixelBuffer)
        let ciCropRect = CGRect(
            x: cropX,
            y: srcHeight - cropY - cropH,
            width: cropW,
            height: cropH
        )
        guard let cgImage = sharedCIContext.createCGImage(ciImage, from: ciCropRect) else {
            return nil
        }
        return makePixelBuffer(from: cgImage)
    }

    /// Extracts tight-stride Luma8 directly from a `CVPixelBuffer` using Accelerate
    /// (`vImageMatrixMultiply_ARGB8888ToPlanar8`) into caller-owned reusable `scratch` storage,
    /// avoiding any full-frame 32-bit color buffer allocation or RGBA swizzle.
    public static func makeLuma8Buffer(
        from cvPixelBuffer: CVPixelBuffer,
        into scratch: inout [UInt8]
    ) -> PixelBuffer? {
        let width = CVPixelBufferGetWidth(cvPixelBuffer)
        let height = CVPixelBufferGetHeight(cvPixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let (totalPixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, totalPixels > 0 else { return nil }

        let pixelFormat = CVPixelBufferGetPixelFormatType(cvPixelBuffer)
        let matrix: [Int16]?
        switch pixelFormat {
        case kCVPixelFormatType_32BGRA:
            // BGRA byte order [B, G, R, A] -> (29*B + 150*G + 77*R) >> 8
            matrix = [29, 150, 77, 0]
        case kCVPixelFormatType_32RGBA:
            // RGBA byte order [R, G, B, A] -> (77*R + 150*G + 29*B) >> 8
            matrix = [77, 150, 29, 0]
        case kCVPixelFormatType_32ARGB:
            // ARGB byte order [A, R, G, B] -> (77*R + 150*G + 29*B) >> 8
            matrix = [0, 77, 150, 29]
        default:
            matrix = nil
        }

        if let matrix {
            let lockStatus = CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly)
            guard lockStatus == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly) }

            guard let baseAddress = CVPixelBufferGetBaseAddress(cvPixelBuffer) else {
                return nil
            }
            let srcBytesPerRow = CVPixelBufferGetBytesPerRow(cvPixelBuffer)
            guard srcBytesPerRow >= width * 4 else { return nil }

            if scratch.count != totalPixels {
                scratch = [UInt8](repeating: 0, count: totalPixels)
            }

            let converted: Bool = scratch.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.baseAddress else { return false }
                var srcVImage = vImage_Buffer(
                    data: baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: srcBytesPerRow
                )
                var dstVImage = vImage_Buffer(
                    data: dstBase,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width
                )
                let err = vImageMatrixMultiply_ARGB8888ToPlanar8(
                    &srcVImage,
                    &dstVImage,
                    matrix,
                    256,
                    nil,
                    0,
                    vImage_Flags(kvImageNoFlags)
                )
                if err != kvImageNoError {
                    let srcBytes = baseAddress.assumingMemoryBound(to: UInt8.self)
                    let dstBytes = dstBase.assumingMemoryBound(to: UInt8.self)
                    let c0 = Int(matrix[0])
                    let c1 = Int(matrix[1])
                    let c2 = Int(matrix[2])
                    let c3 = Int(matrix[3])
                    for y in 0..<height {
                        let sRow = y * srcBytesPerRow
                        let dRow = y * width
                        var x = 0
                        var sOff = sRow
                        while x < width {
                            let luma = (
                                c0 * Int(srcBytes[sOff])
                                + c1 * Int(srcBytes[sOff + 1])
                                + c2 * Int(srcBytes[sOff + 2])
                                + c3 * Int(srcBytes[sOff + 3])
                            ) >> 8
                            dstBytes[dRow + x] = UInt8(clamping: luma)
                            x += 1
                            sOff += 4
                        }
                    }
                }
                return true
            }

            guard converted else { return nil }
            return PixelBuffer(
                width: width,
                height: height,
                format: .luma8,
                bytesPerRow: width,
                bytes: scratch
            )
        }

        // Fallback for non-32-bit packed formats (e.g. YCbCr 420v/420f or 10-bit surfaces).
        return makePixelBuffer(from: cvPixelBuffer)?.toLuma8()
    }

    /// Copies ONLY rows `[startY ..< startY + height]` from `cvPixelBuffer` in native `.bgra8` format
    /// using direct `memcpy` (zero channel swizzle on macOS `kCVPixelFormatType_32BGRA`).
    public static func extractBGRARows(
        from cvPixelBuffer: CVPixelBuffer,
        startY: Int,
        height: Int
    ) -> PixelBuffer? {
        let srcWidth = CVPixelBufferGetWidth(cvPixelBuffer)
        let srcHeight = CVPixelBufferGetHeight(cvPixelBuffer)
        guard srcWidth > 0,
              srcHeight > 0,
              startY >= 0,
              height > 0,
              startY + height <= srcHeight else {
            return nil
        }

        let (dstBytesPerRow, rowOverflow) = srcWidth.multipliedReportingOverflow(by: 4)
        let (totalBytes, totalOverflow) = dstBytesPerRow.multipliedReportingOverflow(by: height)
        guard !rowOverflow, !totalOverflow, totalBytes > 0 else { return nil }

        let pixelFormat = CVPixelBufferGetPixelFormatType(cvPixelBuffer)

        if pixelFormat == kCVPixelFormatType_32BGRA ||
            pixelFormat == kCVPixelFormatType_32RGBA ||
            pixelFormat == kCVPixelFormatType_32ARGB {
            let lockStatus = CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly)
            guard lockStatus == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly) }

            guard let baseAddress = CVPixelBufferGetBaseAddress(cvPixelBuffer) else {
                return nil
            }
            let srcBytesPerRow = CVPixelBufferGetBytesPerRow(cvPixelBuffer)
            guard srcBytesPerRow >= dstBytesPerRow else { return nil }

            let srcStart = baseAddress.advanced(by: startY * srcBytesPerRow)
            var extracted = false
            let out = [UInt8](unsafeUninitializedCapacity: totalBytes) { dstBuf, initializedCount in
                guard let dstBytes = dstBuf.baseAddress else {
                    initializedCount = 0
                    return
                }
                let dstBase = UnsafeMutableRawPointer(dstBytes)

                switch pixelFormat {
                case kCVPixelFormatType_32BGRA:
                    if srcBytesPerRow == dstBytesPerRow {
                        memcpy(dstBase, srcStart, totalBytes)
                    } else {
                        for row in 0..<height {
                            memcpy(
                                dstBase.advanced(by: row * dstBytesPerRow),
                                srcStart.advanced(by: row * srcBytesPerRow),
                                dstBytesPerRow
                            )
                        }
                    }
                    initializedCount = totalBytes
                    extracted = true

                case kCVPixelFormatType_32RGBA:
                    var srcVImage = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcStart),
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(srcWidth),
                        rowBytes: srcBytesPerRow
                    )
                    var dstVImage = vImage_Buffer(
                        data: dstBase,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(srcWidth),
                        rowBytes: dstBytesPerRow
                    )
                    let permuteMap: [UInt8] = [2, 1, 0, 3]
                    let err = vImagePermuteChannels_ARGB8888(
                        &srcVImage,
                        &dstVImage,
                        permuteMap,
                        vImage_Flags(kvImageNoFlags)
                    )
                    if err != kvImageNoError {
                        let srcBytes = srcStart.assumingMemoryBound(to: UInt8.self)
                        for row in 0..<height {
                            let sRow = row * srcBytesPerRow
                            let dRow = row * dstBytesPerRow
                            var x = 0
                            while x < dstBytesPerRow {
                                dstBytes[dRow + x] = srcBytes[sRow + x + 2]
                                dstBytes[dRow + x + 1] = srcBytes[sRow + x + 1]
                                dstBytes[dRow + x + 2] = srcBytes[sRow + x]
                                dstBytes[dRow + x + 3] = srcBytes[sRow + x + 3]
                                x += 4
                            }
                        }
                    }
                    initializedCount = totalBytes
                    extracted = true

                case kCVPixelFormatType_32ARGB:
                    var srcVImage = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcStart),
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(srcWidth),
                        rowBytes: srcBytesPerRow
                    )
                    var dstVImage = vImage_Buffer(
                        data: dstBase,
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(srcWidth),
                        rowBytes: dstBytesPerRow
                    )
                    let permuteMap: [UInt8] = [3, 2, 1, 0]
                    let err = vImagePermuteChannels_ARGB8888(
                        &srcVImage,
                        &dstVImage,
                        permuteMap,
                        vImage_Flags(kvImageNoFlags)
                    )
                    if err != kvImageNoError {
                        let srcBytes = srcStart.assumingMemoryBound(to: UInt8.self)
                        for row in 0..<height {
                            let sRow = row * srcBytesPerRow
                            let dRow = row * dstBytesPerRow
                            var x = 0
                            while x < dstBytesPerRow {
                                dstBytes[dRow + x] = srcBytes[sRow + x + 3]
                                dstBytes[dRow + x + 1] = srcBytes[sRow + x + 2]
                                dstBytes[dRow + x + 2] = srcBytes[sRow + x + 1]
                                dstBytes[dRow + x + 3] = srcBytes[sRow + x]
                                x += 4
                            }
                        }
                    }
                    initializedCount = totalBytes
                    extracted = true

                default:
                    initializedCount = 0
                }
            }

            guard extracted else { return nil }
            return PixelBuffer(
                width: srcWidth,
                height: height,
                format: .bgra8,
                bytesPerRow: dstBytesPerRow,
                bytes: out
            )
        }

        // Fallback for non-32-bit packed formats: convert cropped slice then swizzle RGBA8 -> BGRA8.
        guard let rgba = makePixelBuffer(
            from: cvPixelBuffer,
            cropPixelRect: CGRect(x: 0, y: startY, width: srcWidth, height: height)
        ) else {
            return nil
        }
        var bgraBytes = rgba.bytes
        var i = 0
        while i + 3 < bgraBytes.count {
            let r = bgraBytes[i]
            bgraBytes[i] = bgraBytes[i + 2]
            bgraBytes[i + 2] = r
            i += 4
        }
        return PixelBuffer(
            width: rgba.width,
            height: rgba.height,
            format: .bgra8,
            bytesPerRow: rgba.bytesPerRow,
            bytes: bgraBytes
        )
    }

    /// Captures a 16x16 (256-point) direct 32-bit pixel grid from `cvPixelBuffer` for sub-microsecond
    /// L0 duplicate-frame pre-filtering without allocating pixel buffers.
    public static func captureProbeSamples(
        from cvPixelBuffer: CVPixelBuffer,
        out: inout [UInt32]
    ) -> (width: Int, height: Int)? {
        let pixelFormat = CVPixelBufferGetPixelFormatType(cvPixelBuffer)
        guard pixelFormat == kCVPixelFormatType_32BGRA ||
            pixelFormat == kCVPixelFormatType_32RGBA ||
            pixelFormat == kCVPixelFormatType_32ARGB else {
            return nil
        }

        let width = CVPixelBufferGetWidth(cvPixelBuffer)
        let height = CVPixelBufferGetHeight(cvPixelBuffer)
        guard width > 0, height > 0 else { return nil }

        let lockStatus = CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(cvPixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(cvPixelBuffer)
        guard bytesPerRow >= width * 4 else { return nil }

        if out.count != 256 {
            out = [UInt32](repeating: 0, count: 256)
        }

        out.withUnsafeMutableBufferPointer { dstBuf in
            guard let dst = dstBuf.baseAddress else { return }
            var idx = 0
            for gy in 0..<16 {
                let y = min(height - 1, ((gy * 2 + 1) * height) / 32)
                let rowOff = y * bytesPerRow
                for gx in 0..<16 {
                    let x = min(width - 1, ((gx * 2 + 1) * width) / 32)
                    dst[idx] = baseAddress.loadUnaligned(fromByteOffset: rowOff + x * 4, as: UInt32.self)
                    idx += 1
                }
            }
        }
        return (width, height)
    }

    /// Sub-microsecond 16x16 direct BGRA/RGBA probe check returning `true` if `cvPixelBuffer` is
    /// stationary relative to `previousProbes` (tolerating <= 3 channel noise and <= 3 localized blink points).
    public static func isLikelyIdentical(
        cvPixelBuffer: CVPixelBuffer,
        previousProbes: [UInt32],
        expectedWidth: Int,
        expectedHeight: Int
    ) -> Bool {
        guard previousProbes.count == 256, expectedWidth > 0, expectedHeight > 0 else {
            return false
        }
        let pixelFormat = CVPixelBufferGetPixelFormatType(cvPixelBuffer)
        guard pixelFormat == kCVPixelFormatType_32BGRA ||
            pixelFormat == kCVPixelFormatType_32RGBA ||
            pixelFormat == kCVPixelFormatType_32ARGB else {
            return false
        }

        let width = CVPixelBufferGetWidth(cvPixelBuffer)
        let height = CVPixelBufferGetHeight(cvPixelBuffer)
        guard width == expectedWidth, height == expectedHeight else {
            return false
        }

        let lockStatus = CVPixelBufferLockBaseAddress(cvPixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(cvPixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(cvPixelBuffer) else { return false }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(cvPixelBuffer)
        guard bytesPerRow >= width * 4 else { return false }

        return previousProbes.withUnsafeBufferPointer { prevBuf in
            guard let prev = prevBuf.baseAddress else { return false }
            var outliers = 0
            var idx = 0
            for gy in 0..<16 {
                let y = min(height - 1, ((gy * 2 + 1) * height) / 32)
                let rowOff = y * bytesPerRow
                for gx in 0..<16 {
                    let x = min(width - 1, ((gx * 2 + 1) * width) / 32)
                    let curWord = baseAddress.loadUnaligned(fromByteOffset: rowOff + x * 4, as: UInt32.self)
                    let prevWord = prev[idx]
                    idx += 1
                    if curWord == prevWord { continue }

                    let d0 = abs(Int(curWord & 0xFF) - Int(prevWord & 0xFF))
                    let d1 = abs(Int((curWord >> 8) & 0xFF) - Int((prevWord >> 8) & 0xFF))
                    let d2 = abs(Int((curWord >> 16) & 0xFF) - Int((prevWord >> 16) & 0xFF))
                    let d3 = abs(Int((curWord >> 24) & 0xFF) - Int((prevWord >> 24) & 0xFF))
                    if d0 > 3 || d1 > 3 || d2 > 3 || d3 > 3 {
                        outliers += 1
                        if outliers > 3 {
                            return false
                        }
                    }
                }
            }
            return true
        }
    }

    /// Composes `session` directly into a single 64-byte-aligned owned buffer handed to `CGDataProvider`
    /// without allocating an intermediate `PixelBuffer` or copying pixel bytes twice.
    public static func makeOwnedCGImage(
        from session: ScrollStitchSession,
        trimTopPixels: Int = 0,
        trimBottomPixels: Int = 0
    ) -> CGImage? {
        guard let layout = session.finalImageLayout(
            trimTopPixels: trimTopPixels,
            trimBottomPixels: trimBottomPixels
        ) else {
            return nil
        }

        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: layout.totalBytes, alignment: 64)
        let bytePtr = rawPtr.assumingMemoryBound(to: UInt8.self)
        guard session.composeFinalBytes(
            into: bytePtr,
            byteCount: layout.totalBytes,
            trimTopPixels: trimTopPixels,
            trimBottomPixels: trimBottomPixels
        ) != nil else {
            rawPtr.deallocate()
            return nil
        }

        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: rawPtr,
            size: layout.totalBytes,
            releaseData: { _, data, _ in
                data.deallocate()
            }
        ) else {
            rawPtr.deallocate()
            return nil
        }

        return makeCGImage(
            width: layout.width,
            height: layout.height,
            format: layout.format,
            bytesPerRow: layout.bytesPerRow,
            provider: provider
        )
    }

    /// Creates a `CGImage` backed by a single owned allocation of `buffer`'s pixel bytes (`.rgba8`, `.bgra8`, or `.luma8`).
    public static func makeCGImage(from buffer: PixelBuffer) -> CGImage? {
        guard !buffer.isEmpty else { return nil }
        let requiredByteCount = buffer.bytesPerRow * buffer.height
        guard requiredByteCount > 0, buffer.bytes.count >= requiredByteCount else { return nil }

        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: requiredByteCount, alignment: 64)
        buffer.bytes.withUnsafeBytes { srcRaw in
            if let srcBase = srcRaw.baseAddress {
                memcpy(rawPtr, srcBase, requiredByteCount)
            }
        }

        guard let provider = CGDataProvider(
            dataInfo: nil,
            data: rawPtr,
            size: requiredByteCount,
            releaseData: { _, data, _ in
                data.deallocate()
            }
        ) else {
            rawPtr.deallocate()
            return nil
        }

        return makeCGImage(
            width: buffer.width,
            height: buffer.height,
            format: buffer.format,
            bytesPerRow: buffer.bytesPerRow,
            provider: provider
        )
    }

    private static func makeCGImage(
        width: Int,
        height: Int,
        format: VelaShotCore.PixelFormat,
        bytesPerRow: Int,
        provider: CGDataProvider
    ) -> CGImage? {
        switch format {
        case .rgba8:
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            )
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )

        case .bgra8:
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            )
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )

        case .luma8:
            let colorSpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
            return CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        }
    }

    /// Convenience helper creating an `NSImage` sized cleanly in logical points for UI previews.
    public static func makeNSImage(from buffer: PixelBuffer, scaleFactor: Double = 1.0) -> NSImage? {
        guard let cgImage = makeCGImage(from: buffer) else { return nil }
        let scale = scaleFactor > 0 ? scaleFactor : 1.0
        let logicalSize = NSSize(
            width: Double(buffer.width) / scale,
            height: Double(buffer.height) / scale
        )
        return NSImage(cgImage: cgImage, size: logicalSize)
    }
}
